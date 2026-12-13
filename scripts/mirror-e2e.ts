#!/usr/bin/env bun
// Terminal mirroring fidelity: a replica (Ghostty's VT core, the one the
// phone runs) restored from a snapshot and fed every frame after it must
// equal a fresh snapshot of the same terminal: same characters, styles,
// colors, cursor, modes, scrollback. Exercises what breaks naive mirrors:
// wide characters, hyperlinks, 20k lines of scrollback, the alternate
// screen, a window resize (reflow), joining while a sequence is half
// written, a config reload (a change made without pty bytes), closing the
// tab.
//
// The replica is Packages/PigeonKit's mirror-check, following a tab
// through the driver's /mirror routes (no network, no crypto: this tests
// the kernel feed and the snapshot format, nothing else).
//
// Needs the dev instance (scripts/pigeonctl launch) and
// vendor/ghostty-vt-out (scripts/build-ghostty-vt.sh). Opens its own tab and
// closes it; restores the sidebar.
import { buildKitProduct } from "./pigeonkit-build";

const PORT = 8790;
const DRIVER = `http://127.0.0.1:${PORT}`;

let failures = 0;
const check = (name: string, ok: boolean, detail = "") => {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${!ok && detail ? `\n     ${detail}` : ""}`);
  if (!ok) failures++;
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const driver = async (method: string, path: string, body?: unknown) => {
  const response = await fetch(DRIVER + path, {
    method,
    body: body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body),
  });
  const text = await response.text();
  try { return JSON.parse(text); } catch { return text; }
};
const run = async (command: string) => {
  await driver("POST", "/input/text", command);
  await driver("POST", "/input/key", { key: "enter" });
};

const binary = await buildKitProduct("mirror-check");

/// One replica following a tab; ask it to verify against a fresh snapshot.
class Replica {
  private proc;
  private lines: string[] = [];
  private waiters: ((line: string) => void)[] = [];
  constructor(tab: string) {
    this.proc = Bun.spawn([binary, String(PORT), tab], { stdin: "pipe", stdout: "pipe", stderr: "inherit" });
    (async () => {
      let buffer = "";
      for await (const chunk of this.proc.stdout) {
        buffer += new TextDecoder().decode(chunk);
        let newline;
        while ((newline = buffer.indexOf("\n")) >= 0) {
          const line = buffer.slice(0, newline);
          buffer = buffer.slice(newline + 1);
          const waiter = this.waiters.shift();
          if (waiter) waiter(line); else this.lines.push(line);
        }
      }
    })();
  }
  private ask(command: string): Promise<any> {
    this.proc.stdin.write(command + "\n");
    this.proc.stdin.flush();
    const queued = this.lines.shift();
    if (queued !== undefined) return Promise.resolve(JSON.parse(queued));
    return new Promise((resolve) => this.waiters.push((line) => resolve(JSON.parse(line))));
  }
  verify(): Promise<any> { return this.ask("verify"); }
  text(): Promise<any> { return this.ask("text"); }
  screen(overscan = 0): Promise<any> { return this.ask(overscan ? `screen ${overscan}` : "screen"); }
  slow(seconds: number): Promise<any> { return this.ask(`slow ${seconds}`); }
  quit() { this.proc.stdin.write("quit\n"); this.proc.stdin.flush(); }
}

/// Verify, retrying when output was still arriving (a fresh snapshot is
/// only comparable once the terminal is quiet).
/// The render oracle: the viewport the phone would draw (ReplicaScreen, built
/// from the VT core's render state) shows the same characters as the Mac's
/// viewport. The Mac joins soft-wrapped rows into one line and the phone
/// keeps rows, so both are compared with each line's trailing blanks
/// dropped and the lines run together.
const runTogether = (text: string) => text.split("\n").map((line) => line.replace(/\s+$/, "")).join("");
async function screenMatches(replica: Replica, name: string) {
  let mac = "", phone: any = {};
  for (let attempt = 0; attempt < 5; attempt++) {
    mac = await (await fetch(`${DRIVER}/text?viewport=1&id=${tab}`)).text();
    phone = await replica.screen();
    if (runTogether(mac) === runTogether(phone.text ?? "")) break;
    await sleep(300);
  }
  check(name, runTogether(mac) === runTogether(phone.text ?? ""),
    `mac:   ${JSON.stringify(mac.slice(-400))}\n     phone: ${JSON.stringify((phone.text ?? JSON.stringify(phone)).slice(-400))}`);
}

async function verify(replica: Replica, name: string, extra?: (r: any) => [boolean, string]) {
  let result: any;
  for (let attempt = 0; attempt < 5; attempt++) {
    result = await replica.verify();
    if (result.error !== "terminal was not quiet") break;
  }
  const [extraOK, extraDetail] = extra ? extra(result) : [true, ""];
  check(name, result.ok === true && extraOK,
    result.error ?? result.diff ?? extraDetail ?? JSON.stringify(result));
  return result;
}

const sidebar = await driver("GET", "/sidebar");
const tab: string = (await driver("POST", "/tabs/new")).id;
await sleep(1500);

const replica = new Replica(tab);
await sleep(500);
let result = await verify(replica, "a fresh replica equals the terminal");
check("it started from one snapshot", result.snapshots === 1, JSON.stringify(result));

await run(String.raw`printf '\e[31mred \e[1;4;38;5;208mbold-orange\e[0m \e[38;2;10;200;90mtruecolor\e[0m 中文全角 カタカナ é 👩‍👩‍👧 \e]8;;https://example.com\e\\link\e]8;;\e\\ \e[7mreverse\e[0m\n'`);
await sleep(500);
await verify(replica, "styles, 256/true color, wide and combining characters, emoji, hyperlinks");
await screenMatches(replica, "the phone draws the same viewport (styles, wide characters)");

await run("seq 1 20000");
await sleep(2500);
result = await verify(replica, "20k lines of scrollback", (r) => [r.bytes > 100_000, `only ${r.bytes} bytes`]);
// With more room on the phone than the Mac's grid, the rows above the
// viewport come from scrollback (overscan); the viewport itself is
// unchanged.
let overscan = await replica.screen(3);
check("overscan captures scrollback above the viewport",
  overscan.rowsAbove === 3 && overscan.captured === overscan.rows + 3 && overscan.scrollTotal > overscan.rows,
  JSON.stringify({ ...overscan, text: undefined }));
const lastBefore = (overscan.text ?? "").split("\n").filter((l: string) => l.trim() !== "").at(-1);
overscan = await replica.screen(0);
check("…without changing the viewport", (overscan.text ?? "").split("\n").filter((l: string) => l.trim() !== "").at(-1) === lastBefore,
  JSON.stringify(overscan.text?.slice(-200)));

await run("seq 1 500 | less");
await sleep(1000);
await verify(replica, "alternate screen (less)");
await screenMatches(replica, "the phone draws the alternate screen");
await driver("POST", "/input/text", "q");
await sleep(500);
await verify(replica, "back to the primary screen");

// A narrower window: the shell redraws, the primary screen reflows.
await run("printf '%0200d\\n' 0");
await sleep(300);
const before = (await replica.verify()).resizes ?? 0;
await driver("POST", "/sidebar", { width: 420 });
await driver("POST", "/sidebar", { collapsed: false });
await sleep(800);
await driver("POST", "/sidebar", { width: 200 });
await sleep(800);
await verify(replica, "resize and reflow", (r) => [r.resizes > before, `resizes ${before} → ${r.resizes}`]);
await screenMatches(replica, "the phone draws the reflowed viewport");

// Synchronized output: a program that starts a hold wants the frame from
// before it left on screen until it's done. The phone keeps that frame,
// and gives up on holds longer than a second. (printf assembles the marker
// so the typed command line doesn't already show it.)
await run(String.raw`printf '\e[?2026h'; printf 'sync-%s\n' held; sleep 3; printf '\e[?2026l'`);
await sleep(500);
let held = await replica.screen();
check("a held screen keeps the frame from before the hold", !(held.text ?? "").includes("sync-held"), held.text);
await sleep(1200);
held = await replica.screen();
check("a hold longer than a second is ignored", (held.text ?? "").includes("sync-held"), held.text);
await sleep(2000);
await verify(replica, "after the hold the replica still equals the terminal");

// Join while a hyperlink sequence is half written: the snapshot must
// carry the unfinished sequence so the rest lands the same way.
await run(String.raw`printf '\e]8;;https://half.example/'; sleep 2; printf 'path\e\\joined\e]8;;\e\\ \e[38;5;'; sleep 2; printf '33mtail\e[0m\n'`);
await sleep(700);
const late = new Replica(tab);
await sleep(2000);
await sleep(2500);
await verify(late, "joined mid-sequence (OSC 8, then CSI): continuation carried over");
await verify(replica, "the original replica agrees");
const lateText: string = (await late.text()).text;
check("the late replica shows the finished line", /pathjoined tail/.test(lateText) === false && /joined tail/.test(lateText),
  lateText.split("\n").filter((l) => l.includes("joined")).join(" | "));
late.quit();

// Kitty keyboard flags, bracketed paste, cursor style: state that is
// not visible text but changes how the phone must encode keys.
await run(String.raw`printf '\e[>5u\e[?2004h\e[5 q'`);
await sleep(400);
await verify(replica, "kitty keyboard flags, modes and cursor style");
await run(String.raw`printf '\e[<u\e[?2004l\e[0 q'`);
await sleep(300);

// Colors set by the program, then reset to the configured defaults
// (which travel in the snapshot), and the cursor style back to default.
await run(String.raw`printf '\e]4;1;#123456\a\e]10;#abcdef\a\e]11;#202020\a\e[4 q\e[31mpalette\e[0m\n'`);
await sleep(400);
await verify(replica, "OSC 4/10/11 colors and a cursor style set by the program");
await run(String.raw`printf '\e]104\a\e]110\a\e]111\a\e[0 q'`);
await sleep(400);
await verify(replica, "OSC 104/110/111 resets and cursor style back to default");

// RIS: a full reset made by the program (pty bytes, not the binding).
await run(String.raw`printf 'before\e[?1049h\e[31m\ecafter reset\n'`);
await sleep(400);
await verify(replica, "full reset (RIS) from the program");

// A Kitty image the Mac reads from a file the phone doesn't have: the
// kernel asks for a resync, and the snapshot carries the pixels.
const pixels = "/tmp/pigeon-mirror-e2e.rgb";
await Bun.write(pixels, new Uint8Array(4 * 4 * 3).fill(200));
const pathB64 = Buffer.from(pixels).toString("base64");
const imageSnapshots = (await replica.verify()).snapshots;
await run(`printf '\\e_Ga=T,t=f,f=24,s=4,v=4,q=2;${pathB64}\\e\\\\'; echo ' image-sent'`);
await sleep(800);
await verify(replica, "Kitty image from a file resyncs", (r) => [r.snapshots > imageSnapshots, `snapshots ${imageSnapshots} → ${r.snapshots}`]);

// A flood, with a viewer joining in the middle of it and another one
// reading slowly (a phone on a bad link): the slow one falls more than the
// budget behind and is caught up by spaced-out snapshots, never by making
// the terminal wait.
const slow = new Replica(tab);
await sleep(600);
await slow.slow(1.5);
const floodStart = Date.now();
await run(String.raw`yes "$(printf '%0120d' 7)" | head -c 40000000; echo flood-done`);
await sleep(700);
const joiner = new Replica(tab);
for (let i = 0; i < 60; i++) {
  await sleep(500);
  const text: string = (await joiner.text()).text ?? "";
  if (text.includes("flood-done")) break;
}
const floodSeconds = (Date.now() - floodStart) / 1000;
await slow.slow(0);
await verify(joiner, "joined in the middle of a 40 MB flood");
await verify(replica, "the original replica kept up");
result = await verify(slow, "a slow viewer catches up by snapshots", (r) => [r.snapshots > 1, `snapshots ${r.snapshots}`]);
console.log(`     (flood took ${floodSeconds.toFixed(1)} s; slow viewer used ${result.snapshots} snapshots)`);
joiner.quit();
slow.quit();

// Scrollback at its limit: a viewer restored from a snapshot, then more
// output, so both sides prune history. Short lines (many rows per page).
await run("seq 1 2500000; echo seq-done");
for (let i = 0; i < 60; i++) {
  await sleep(500);
  if (/seq-done/.test((await replica.text()).text ?? "")) break;
}
await sleep(500);
const restored = new Replica(tab);
await sleep(800);
await run("for i in $(seq 1 20); do echo after-limit-$i; done");
await sleep(800);
// Only meaningful if history was actually pruned: the oldest line left is
// no longer seq's first. (macOS seq prints numbers past a million as
// floats: 2.45726e+06.)
const oldest = ((await restored.text()).text ?? "").split("\n").find((line: string) => line.trim() !== "");
check("the terminal reached its scrollback limit", oldest !== undefined && Number(oldest) > 1,
  `oldest line: ${JSON.stringify(oldest)}`);
await verify(restored, "a snapshot-restored viewer prunes history like the terminal");
await verify(replica, "a viewer that followed all along does too");
restored.quit();

// A config reload changes colors without pty bytes: the kernel says
// resync and the replica gets a new snapshot.
const snapshotsBefore = (await replica.verify()).snapshots;
await driver("POST", "/config/reload");
await sleep(800);
await verify(replica, "config reload resyncs", (r) => [r.snapshots > snapshotsBefore, `snapshots ${snapshotsBefore} → ${r.snapshots}`]);

await driver("POST", "/tabs/close", { id: tab });
await sleep(500);
const closed = await replica.verify();
check("closing the tab ends the mirror", closed.closed === true, JSON.stringify(closed));
replica.quit();

if (sidebar.collapsed) await driver("POST", "/sidebar", { collapsed: true });
if (sidebar.width) await driver("POST", "/sidebar", { width: sidebar.width });

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);
