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
import { $ } from "bun";

const PORT = 8790;
const DRIVER = `http://127.0.0.1:${PORT}`;
const ROOT = new URL("..", import.meta.url).pathname;
const KIT = `${ROOT}Packages/PigeonKit`;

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

await $`/usr/bin/swift build --package-path ${KIT} --product mirror-check`.quiet();
const binary = `${KIT}/.build/debug/mirror-check`;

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
  quit() { this.proc.stdin.write("quit\n"); this.proc.stdin.flush(); }
}

/// Verify, retrying when output was still arriving (a fresh snapshot is
/// only comparable once the terminal is quiet).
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

await run("seq 1 20000");
await sleep(2500);
result = await verify(replica, "20k lines of scrollback", (r) => [r.bytes > 100_000, `only ${r.bytes} bytes`]);

await run("seq 1 500 | less");
await sleep(1000);
await verify(replica, "alternate screen (less)");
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
