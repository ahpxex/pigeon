#!/usr/bin/env bun
// The iPhone app (ios/) end to end on the simulator, against the dev
// instance over the real link:
//
// - pairing: a link from outside the app only asks (name, fingerprint)
//   and pairs nothing until confirmed; cancelling declines; a confirmed
//   link pairs;
// - the Mac's tab list arrives;
// - what the app draws for a tab equals the Mac's viewport, before and
//   after output (as text: styles are compared by mirror-e2e);
// - the keyboard: a tap focuses the terminal and the keyboard comes up
//   below it, not over it; the bar's ctrl latches for the next key and
//   is used up by it;
// - typing from the app: text, Return, paste, ctrl-C;
// - fitted to the phone (the default): lines rewrapped to its width, a
//   long line whole, nothing past the right edge, the prompt on the last
//   row; a bigger font rewraps narrower; scrolled up, output arriving
//   below doesn't move what is shown, and back at the end it follows; a
//   program's own screen (smcup) shows as the Mac's grid, and the fitted
//   view comes back after it;
// - the Mac's layout (grid): scrolled up, the rows drawn are the Mac's
//   rows there; back at the bottom it follows output again; zoom: wider
//   than the screen, a sideways pan holds, output, scrollback and the
//   cursor's column while typing all still right;
// - a coding agent's tab (the stand-in agent, real hooks) opens as a
//   chat: a message written there is typed into the agent; its prompt,
//   working state and final reply show up; a tool approval and a
//   question are answered from their cards; the terminal view is a tap
//   away, and shows as the Mac's grid (agents draw for the Mac's width);
// - background and back with a tab open, and the Mac's iPhone switch off
//   and on: the app reconnects and catches up;
// - relaunching the app reconnects to the paired Mac without a code.
//
// The app is driven through its Debug-only automation inbox
// (ios/Sources/App/Automation.swift): commands are JSON files in its data
// container plus a Darwin notification; it reports state and the screen
// it draws in Documents/automation/state.json.
//
// Needs the dev instance (scripts/pigeonctl launch), Xcode with an iOS
// simulator runtime, and vendor/ghostty-vt-out. Builds the app (pass
// --no-build to reuse ios/build), uses the booted simulator or boots
// "iPhone 17 Pro" (IOS_SIMULATOR=<udid|name> overrides), reinstalls the
// app so it starts unpaired, turns the iPhone link on for the run and
// restores it, opens and closes its own tab, and unpairs on both sides.
import { $ } from "bun";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { startLocalRelay } from "../relay/test/local-relay.ts";

const ROOT = join(import.meta.dir, "..");
const DRIVER = "http://127.0.0.1:8790";
const BUNDLE = "dev.ahpx.pigeon.mobile";
const APP = join(ROOT, "ios/build/Build/Products/Debug-iphonesimulator/Pigeon.app");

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
async function until(what: () => Promise<boolean>, timeout = 8000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await what()) return true;
    await sleep(150);
  }
  return false;
}
/// Screen text as both sides compare it: no trailing blanks on a line, no
/// trailing empty lines.
const normalize = (text: string) =>
  text.split("\n").map((line) => line.replace(/\s+$/, "")).join("\n").replace(/\n+$/, "");

// MARK: Simulator

async function simulator(): Promise<string> {
  const wanted = process.env.IOS_SIMULATOR;
  const list = JSON.parse(await $`xcrun simctl list devices available --json`.text());
  const devices: { udid: string; name: string; state: string }[] =
    Object.entries(list.devices).filter(([runtime]) => runtime.includes("iOS")).flatMap(([, d]) => d as any);
  const device = wanted
    ? devices.find((d) => d.udid === wanted || d.name === wanted)
    : devices.find((d) => d.state === "Booted") ?? devices.find((d) => d.name === "iPhone 17 Pro");
  if (!device) throw new Error(`no simulator ${wanted ?? "booted or named iPhone 17 Pro"}`);
  if (device.state !== "Booted") {
    await $`xcrun simctl boot ${device.udid}`.quiet();
    await $`xcrun simctl bootstatus ${device.udid}`.quiet();
  }
  return device.udid;
}

const device = await simulator();

if (!Bun.argv.includes("--no-build")) {
  const project = join(ROOT, "ios/PigeonMobile.xcodeproj");
  // Always: the project is generated from project.yml and the source
  // tree, and a stale one would leave new files out of the build.
  await $`xcodegen generate --spec ${join(ROOT, "ios/project.yml")}`.quiet();
  // Xcode, like SwiftPM, doesn't relink when the VT kernel library is
  // rebuilt (scripts/pigeonkit-build.ts): an app older than it goes.
  const library = join(ROOT, "vendor/ghostty-vt-out/lib/ghostty-vt.xcframework/ios-arm64-simulator/libghostty-vt-fat.a");
  if (!existsSync(library)) {
    console.log(`missing ${library}: run scripts/build-ghostty-vt.sh`);
    process.exit(1);
  }
  // (The linked code is in the executable, or in Pigeon.debug.dylib for
  // debug builds; the bundle directory's own time doesn't move.)
  const linked = ["Pigeon", "Pigeon.debug.dylib"].map((name) => join(APP, name)).filter(existsSync)
    .map((path) => statSync(path).mtimeMs);
  if (linked.length && Math.max(...linked) < statSync(library).mtimeMs) rmSync(APP, { recursive: true });
  const build = await $`xcodebuild -project ${project} -scheme PigeonMobile -destination ${`platform=iOS Simulator,id=${device}`} -derivedDataPath ${join(ROOT, "ios/build")} build-for-testing`.nothrow().quiet();
  if (build.exitCode !== 0) {
    console.log(build.stdout.toString().split("\n").filter((l) => /error:|BUILD FAILED/.test(l)).join("\n"));
    process.exit(1);
  }
}

class PhoneApp {
  private sequence = 0;
  private container = "";

  async launch() {
    await $`xcrun simctl terminate ${device} ${BUNDLE}`.nothrow().quiet();
    await $`xcrun simctl launch ${device} ${BUNDLE} -PigeonAutomation YES`.quiet();
    this.container = (await $`xcrun simctl get_app_container ${device} ${BUNDLE} data`.text()).trim();
    if (!(await until(async () => (await this.read()) !== null))) throw new Error("the app never reported its state");
  }

  private get dir() { return join(this.container, "Documents/automation"); }

  async send(command: Record<string, unknown>) {
    await this.queue(command);
    await $`xcrun simctl spawn ${device} notifyutil -p ${BUNDLE}.automation`.quiet();
  }

  /// For the app's next launch: it runs what is in its inbox when it starts.
  async queue(command: Record<string, unknown>) {
    const name = `${Date.now()}-${String(this.sequence++).padStart(6, "0")}.json`;
    await Bun.write(join(this.dir, "inbox", name), JSON.stringify(command));
  }

  /// The state as last written, without asking for a new one (asking
  /// makes the app run its inbox, which may hold commands meant for its
  /// next launch). Where it is is looked up again: xcodebuild's reinstall
  /// moves the app's data to a new container.
  async peek(): Promise<any | null> {
    const container = await $`xcrun simctl get_app_container ${device} ${BUNDLE} data`.nothrow().quiet();
    if (container.exitCode === 0) this.container = container.text().trim();
    return this.read();
  }

  private async read(): Promise<any | null> {
    try { return JSON.parse(await Bun.file(join(this.dir, "state.json")).text()); } catch { return null; }
  }

  /// A fresh state: asks the app to write it, waits until it has.
  async state(): Promise<any> {
    const before = (await this.read())?.commandsRun ?? -1;
    await this.send({ command: "state" });
    let state: any = null;
    await until(async () => (state = await this.read())?.commandsRun > before, 3000);
    return state;
  }

  async screen(): Promise<any> { return (await this.state())?.screen ?? {}; }
}

// MARK: Run

const initial = await driver("GET", "/mobile/state");
if (typeof initial !== "object") {
  console.log("the dev instance isn't answering; start it with scripts/pigeonctl launch");
  process.exit(1);
}
const knownDevices = new Set((initial.devices ?? []).map((d: any) => d.id));
// A relay run locally (set before the link goes on, so the dev instance
// never reaches the real one).
const relay = await startLocalRelay();
await driver("POST", "/mobile/relay", { url: relay.url });
await driver("POST", "/mobile/enable", { enabled: true });
const { id: tab } = await driver("POST", "/tabs/new");
await sleep(1000);
const run = async (command: string) => {
  await driver("POST", "/tabs/select", { id: tab });
  await driver("POST", "/input/text", command);
  await driver("POST", "/input/key", { key: "enter" });
};
const macViewport = async () => normalize(await driver("GET", `/text?id=${tab}&viewport=1`));
const macScreen = async (): Promise<string> => driver("GET", `/text?id=${tab}`);

await $`xcrun simctl uninstall ${device} ${BUNDLE}`.nothrow().quiet();
await $`xcrun simctl install ${device} ${APP}`.quiet();
const app = new PhoneApp();
let macID = "";
let agentTab = "";
let transcriptBase = "";
let previousTranscriptRoot: string | undefined;
try {
  await app.launch();

  // Pairing: a link from outside only asks.
  await driver("POST", "/mobile/pair");
  const { url, fingerprint } = (await driver("GET", "/mobile/state")).pairing;
  const newDevices = async () =>
    ((await driver("GET", "/mobile/state")).devices ?? []).filter((d: any) => !knownDevices.has(d.id));
  await app.send({ command: "open-link", link: url });
  let offered = "";
  check("an opened link asks first, naming the Mac and the fingerprint the Mac shows", await until(async () =>
    (offered = String((await app.state())?.pairing)).endsWith(`, ${fingerprint})`) && /^[0-9A-F]{4}(-[0-9A-F]{4}){4}$/.test(fingerprint)),
    `${offered} vs ${fingerprint}`);
  await sleep(1500);
  check("and pairs nothing before the answer", (await newDevices()).length === 0
    && (await app.state())?.macs?.length === 0);
  await app.send({ command: "cancel-pairing" });
  check("cancelling declines it", await until(async () => (await app.state())?.pairing === "idle"));
  await sleep(500);
  check("and still nothing is paired", (await newDevices()).length === 0 && (await app.state())?.macs?.length === 0);

  await app.send({ command: "open-link", link: url });
  await until(async () => String((await app.state())?.pairing).startsWith("confirm("));
  await app.send({ command: "confirm-pairing" });
  let mac: any = null;
  check("a confirmed link pairs", await until(async () => {
    const state = await app.state();
    mac = state?.macs?.[0];
    return String(state?.pairing).startsWith("paired") && mac?.status === "connected";
  }, 15000), JSON.stringify({ pairing: (await app.state())?.pairing, mac }));
  macID = mac?.id ?? "";
  check("on the Mac's network the app connects directly", mac?.route === "direct", JSON.stringify(mac));
  check("…and keeps the relay the Mac named", mac?.relay === relay.url, JSON.stringify(mac));
  const phone = (await newDevices())[0];
  check("the Mac lists the app as a connected device", phone?.connected === true, JSON.stringify(phone));

  check("the tab list arrives", await until(async () =>
    (await app.state())?.macs?.[0]?.tabs?.some((t: any) => t.id === tab)));

  // Mirroring.
  await app.send({ command: "open", mac: macID, tab });
  check("the app shows the tab", await until(async () => (await app.screen()).tab === tab));
  await run(`printf '\\e[1;31mred\\e[0m \\e[4munder\\e[0m 中文宽字符 ✓ mark-%d\\n' $((6*7))`);
  let phoneText = "";
  check("Mac output reaches the app", await until(async () =>
    (phoneText = (await app.screen()).text ?? "").includes("mark-42")), phoneText);
  let mac1 = "";
  check("the app's replica shows what the Mac's viewport does", await until(async () =>
    normalize((await app.screen()).text ?? "") === (mac1 = await macViewport())),
    `phone:\n${normalize((await app.screen()).text ?? "")}\nmac:\n${mac1}`);
  const shown = await app.screen();
  // The grid as the Mac's shell sees it.
  await run("echo grid-$(tput lines)x$(tput cols)");
  let grid = "";
  await until(async () => !!(grid = (await macScreen()).match(/^grid-(\d+x\d+)$/m)?.[1] ?? ""));
  check("the app's replica has the Mac's grid", `${shown.rows}x${shown.cols}` === grid, JSON.stringify({ phone: [shown.rows, shown.cols], mac: grid }));

  // The keyboard.
  await app.send({ command: "tap" });
  let terminal: any = null;
  check("a tap focuses the terminal and brings up the keyboard", await until(async () =>
    (terminal = (await app.state())?.terminal)?.firstResponder === true && terminal.keyboardTop != null),
    JSON.stringify(terminal));
  // Where the keyboard bar is on screen, not the keyboard's reported
  // frame: that counts the bar at its height alone at the bottom of the
  // screen, 34 pt taller than over the keys.
  check("the terminal's rows end where the keyboard bar starts: none under it, no band above it",
    terminal?.keyboardBar?.bar?.length === 4 && Math.abs(terminal.bottom - terminal.keyboardBar.bar[1]) <= 0.5,
    JSON.stringify(terminal));
  {
    // Over the keyboard, or alone at the bottom of the screen (a hardware
    // keyboard): either way its keys are whole and clear of the home
    // indicator and the rounded corners.
    const bar = terminal?.keyboardBar ?? {};
    const [bx, by, bw, bh] = bar.bar ?? [0, 0, 0, 0];
    const [fx, fy, , fh] = bar.first ?? [0, 0, 0, 0];
    const bottomInset = bar.safeArea?.[2] ?? 0;
    check("the keyboard bar's keys are whole, inside the screen and clear of the home indicator",
      fh >= 28 && fx >= 8 && fx >= bx && fy >= by && fy + fh <= by + bh - bottomInset + 0.5 && bw > 0,
      JSON.stringify(bar));
  }

  // Typing from the app.
  await app.send({ command: "type", text: "echo typed-$((5*5))" });
  await app.send({ command: "key", name: "enter" });
  check("typed text and Return run on the Mac", await until(async () => /^typed-25$/m.test(await macScreen())));
  await app.send({ command: "paste", text: "echo pasted-$((2*3))" });
  await app.send({ command: "key", name: "enter" });
  check("a paste runs on the Mac", await until(async () => /^pasted-6$/m.test(await macScreen())));
  await app.send({ command: "type", text: "sleep 30" });
  await app.send({ command: "key", name: "enter" });
  await sleep(500);
  await app.send({ command: "key", name: "c", mods: 2 });
  await app.send({ command: "type", text: "echo after-$((3+4))" });
  await app.send({ command: "key", name: "enter" });
  check("ctrl-C interrupts the Mac's foreground program", await until(async () => /^after-7$/m.test(await macScreen())));
  check("the app sees the result", await until(async () => /^after-7$/m.test((await app.screen()).text ?? "")));

  await app.send({ command: "type", text: "sleep 30\n" });
  await sleep(500);
  await app.send({ command: "bar", button: "ctrl" });
  check("the bar's ctrl latches", await until(async () => (await app.state())?.terminal?.latched === 2));
  await app.send({ command: "type", text: "c" });
  check("and the next key uses it up", await until(async () => (await app.state())?.terminal?.latched === 0));
  await app.send({ command: "type", text: "echo latched-$((8*8))\n" });
  check("ctrl + c from the bar interrupts the Mac's program", await until(async () => /^latched-64$/m.test(await macScreen())));

  // Input methods (pinyin, kana…): composed on the phone, committed to
  // the Mac once. What the input method calls, called directly: the
  // system's keyboards can't be driven from here. A fresh word each run,
  // so the shell has nothing in its history to suggest after it.
  const word = Math.random().toString(36).slice(2, 7);
  await app.send({ command: "type", text: "echo ime-" });
  await app.send({ command: "compose", text: `pin ${word}` });
  let composing: any = null;
  check("a composition shows on the phone, over the cursor", await until(async () =>
    (composing = (await app.state())?.terminal?.composition)?.text === `pin ${word}` && composing.frame?.length === 4),
    JSON.stringify(composing));
  await sleep(600);
  check("and nothing of it reaches the Mac", !(await macScreen()).includes(word));
  await app.send({ command: "ime-insert", text: `汉字${word}` });
  check("the chosen candidate reaches the Mac, the pinyin doesn't", await until(async () => {
    const screen = await macScreen();
    return screen.includes(`ime-汉字${word}`) && !screen.includes(`pin ${word}`);
  }));
  await app.send({ command: "bar", button: "ctrl" });
  await app.send({ command: "compose", text: "w" });
  await app.send({ command: "commit" });
  check("a commit is text, and ctrl latched on the bar stays for the next key", await until(async () =>
    (await macScreen()).includes(`ime-汉字${word}w`) && (await app.state())?.terminal?.latched === 2));
  await app.send({ command: "bar", button: "ctrl" });
  await app.send({ command: "compose", text: "q" });
  await app.send({ command: "bar", button: "-" });
  await app.send({ command: "type", text: "\n" });
  check("a bar key mid-composition commits it first, in order", await until(async () =>
    new RegExp(`^ime-汉字${word}wq-$`, "m").test(await macScreen())));
  check("and the composition is gone", (await app.state())?.terminal?.composition == null);

  // Fitted to the phone.
  const fitted = async () => (await app.screen()).fit ?? {};
  check("a tab opens fitted to the phone", (await app.screen()).layout === "fit", (await app.screen()).layout);
  await run("clear");
  const longLine = "long-" + "x".repeat(150) + "-end";
  await run(`printf 'long-%s-end\\n' "$(printf 'x%.0s' $(seq 150))"`);
  let f: any = {};
  check("a line longer than the phone reads whole", await until(async () =>
    (f = await fitted()).lines?.includes(longLine)), JSON.stringify(f.lines?.slice(-4)));
  const macCols = (await app.screen()).cols;
  check("rewrapped narrower than the Mac's grid, nothing past the right edge",
    f.cols < macCols && f.canvasRight <= f.width + 0.5 && Math.abs(f.contentWidth - f.width) < 0.5
      && f.shown.every((row: string) => row.length <= f.cols),
    JSON.stringify({ cols: f.cols, macCols, canvasRight: f.canvasRight, width: f.width, contentWidth: f.contentWidth }));
  check("its rows are the line in pieces of the phone's width",
    f.shown.filter((row: string) => /^(long-)?x+(-end)?$/.test(row)).length === Math.ceil(longLine.length / f.cols),
    JSON.stringify(f.shown));
  check("after clear the Mac's screen starts at the top, the prompt on its last row",
    f.reachesEnd && f.screenTopShown === 0 && f.cursor?.[1] === f.shown.length - 1, JSON.stringify(f));
  await app.send({ command: "font", size: 20 });
  let bigger: any = {};
  check("a bigger font rewraps the same lines narrower", await until(async () =>
    (bigger = await fitted()).fontSize === 20 && bigger.cols < f.cols && bigger.lines?.includes(longLine)
      && bigger.shown.every((row: string) => row.length <= bigger.cols)),
    JSON.stringify({ before: f.cols, after: bigger.cols, fontSize: bigger.fontSize }));
  await app.send({ command: "font", size: 13 });
  await until(async () => (await fitted()).fontSize === 13);
  // For looking at: everyday output, fitted and as the Mac's grid.
  await run(`clear; git --no-pager -C ${process.cwd()} log --oneline -8; ls -la ${process.cwd()}/scripts | head -12; echo shots-$((7*7))`);
  await until(async () => /^shots-49$/m.test(await macScreen()));
  await sleep(800);
  await $`xcrun simctl io ${device} screenshot /tmp/pigeon-ios-fit.png`.nothrow().quiet();
  await app.send({ command: "layout", mode: "grid" });
  await until(async () => (await app.screen()).layout === "grid");
  await sleep(800);
  await $`xcrun simctl io ${device} screenshot /tmp/pigeon-ios-grid.png`.nothrow().quiet();
  await app.send({ command: "layout", mode: "fit" });
  await until(async () => (await app.screen()).layout === "fit");
  await run("clear; seq 1 300");
  check("a full screen ends with the prompt on the last row", await until(async () => {
    f = await fitted();
    return f.shown?.includes("300") && f.cursor?.[1] === f.shown.length - 1 && f.shown.length > 20;
  }), JSON.stringify({ shown: f.shown?.slice(-3), cursor: f.cursor, rows: f.shown?.length }));
  await app.send({ command: "scroll", row: 40 });
  let scrolledUp: any = {};
  let scrolledTerminal: any = {};
  check("scrolled up it stops following", await until(async () => {
    const state = await app.state();
    scrolledUp = state?.screen?.fit;
    scrolledTerminal = state?.terminal;
    return state?.terminal?.following === false && scrolledUp?.shown?.length > 0 && !scrolledUp.shown.includes("300");
  }), JSON.stringify({ shown: scrolledUp?.shown?.slice(0, 3), topRow: scrolledTerminal?.topRow,
                        following: scrolledTerminal?.following }));
  // Row 40 is past the capture around the end: the jump lands on an
  // estimate (blank for a frame) and the row number may change once the
  // capture arrives. Within the capture, what a scroll lands on must stay
  // when the next captures re-place it.
  await sleep(800);
  await app.send({ command: "scroll", by: -20 });
  await sleep(800);
  const landing = (await app.screen()) ?? {};
  check("a scroll within the capture stays on the rows it landed on", landing.scrollLanded?.length > 0
    && JSON.stringify(landing.fit?.shown) === JSON.stringify(landing.scrollLanded),
    JSON.stringify({ landed: landing.scrollLanded?.slice(0, 3), shown: landing.fit?.shown?.slice(0, 3) }));
  await sleep(500);
  const heldRows = JSON.stringify((await fitted()).shown);
  await run("seq 1000 1060");
  await until(async () => /^1060$/m.test(await macScreen()));
  await sleep(1000);
  check("output arriving below doesn't move what is shown", JSON.stringify((await fitted()).shown) === heldRows
    && (await app.state())?.terminal?.following === false,
    `before: ${heldRows.slice(0, 120)} after: ${JSON.stringify((await fitted()).shown).slice(0, 120)}`);
  await app.send({ command: "scroll" });
  check("back at the end it follows and shows the new output", await until(async () => {
    const state = await app.state();
    return state?.terminal?.following === true && state?.screen?.fit?.shown?.includes("1060");
  }));
  // Short lines and lines several phone rows long, scrolled up a few
  // rows at a time, well past the capture around the end: every step
  // moves the rows on screen by exactly the step (nothing jumps, repeats
  // or goes missing where the capture slides or estimates change).
  await run(`clear; for i in $(seq 1 160); do if (( i % 3 == 0 )); then printf 'long%d-%s\\n' $i "$(printf 'y%.0s' $(seq 130))"; else echo short$i; fi; done; echo mixed-done`);
  await until(async () => /^mixed-done$/m.test(await macScreen()));
  await until(async () => (await fitted()).shown?.includes("mixed-done"));
  const step = 5;
  let previous: string[] = (await fitted()).shown;
  let steps = 0;
  let broken = "";
  for (let i = 0; i < 50 && !broken; i++) {
    await app.send({ command: "scroll", by: -step });
    let current: string[] = [];
    // Settled: the same rows twice in a row.
    await until(async () => {
      const first = JSON.stringify((await fitted()).shown);
      await sleep(120);
      const again = JSON.stringify((current = (await fitted()).shown));
      return first === again && again !== JSON.stringify(previous);
    }, 4000);
    const overlap = previous.length - step - 1;
    for (let j = 0; j < overlap; j++) {
      if (current[j + step] !== previous[j]) {
        broken = `step ${i}: row ${j + step} is ${JSON.stringify(current[j + step])}, was ${JSON.stringify(previous[j])} at ${j}`;
        break;
      }
    }
    previous = current;
    steps++;
    if (current.some((row) => row === "short1")) break;
  }
  check(`scrolling up step by step through long and short lines moves exactly by the step (${steps} steps)`,
    !broken && steps >= 30, broken || `only ${steps} steps`);
  await app.send({ command: "scroll" });
  await until(async () => (await app.state())?.terminal?.following === true);

  await run("tput smcup; echo in-program; sleep 3; tput rmcup");
  check("a program's own screen shows as the Mac's grid", await until(async () => {
    const screen = await app.screen();
    return screen.layout === "grid" && /in-program/.test(screen.text ?? "");
  }));
  check("and the fitted view comes back after it", await until(async () => (await app.screen()).layout === "fit", 8000));

  // The Mac's layout (the grid): scrollback.
  await app.send({ command: "layout", mode: "grid" });
  check("Mac Layout shows the grid", await until(async () => (await app.screen()).layout === "grid"));
  // Rows are compared by index with the Mac's text, which joins soft
  // wraps: start from an empty scrollback (the long lines above wrap).
  await run("clear; printf '\\e[3J'; seq 1 300");
  check("output fills the scrollback", await until(async () => /^300$/m.test((await app.screen()).text ?? "")));
  await app.send({ command: "scroll", row: 100 });
  let scrolled: any = null;
  check("scrolling up moves off the live screen", await until(async () => {
    const state = await app.state();
    scrolled = { ...state?.terminal, offset: state?.screen?.offset, atBottom: state?.screen?.atBottom };
    return scrolled.topRow === 100 && scrolled.following === false && scrolled.atBottom === false;
  }), JSON.stringify(scrolled));
  const shownRows = ((await app.screen()).text ?? "").split("\n");
  const macRows = (await macScreen()).split("\n").slice(scrolled.offset, scrolled.offset + shownRows.length);
  check("the rows drawn there are the Mac's rows there",
    normalize(shownRows.join("\n")) === normalize(macRows.join("\n")),
    `phone: ${shownRows.slice(0, 3)} mac: ${macRows.slice(0, 3)}`);
  await app.send({ command: "scroll" });
  check("back at the bottom it follows again", await until(async () => {
    const state = await app.state();
    return state?.terminal?.following === true && state?.screen?.atBottom === true;
  }));
  await run("echo live-$((3*11))");
  check("and shows new output", await until(async () => /^live-33$/m.test((await app.screen()).text ?? "")));

  // Zoomed in: wider than the screen, panning holds, and it still
  // follows, scrolls and shows the cursor where typing goes.
  const zoomed = async () => (await app.state())?.terminal ?? {};
  const before = await zoomed();
  await app.send({ command: "zoom", level: 3 });
  let z: any = null;
  check("zooming makes the text larger than the screen", await until(async () =>
    (z = await zoomed()).fontSize > before.fontSize * 2.5 && z.contentWidth > z.visibleWidth * 2.5),
    JSON.stringify({ before, z }));
  await app.send({ command: "pan", x: 200 });
  await run("echo zoomed-$((4*4))");
  check("zoomed, new output still shows", await until(async () => /^zoomed-16$/m.test((await app.screen()).text ?? "")));
  check("and a sideways pan holds through it", Math.abs((await zoomed()).visibleX - 200) < 1, JSON.stringify(await zoomed()));
  await app.send({ command: "scroll", row: 60 });
  let zs: any = null;
  await until(async () => { const st = await app.state(); zs = st; return st?.terminal?.topRow === 60 && st?.screen?.atBottom === false; });
  const zRows = (zs?.screen?.text ?? "").split("\n");
  const zMac = (await macScreen()).split("\n").slice(zs?.screen?.offset, zs?.screen?.offset + zRows.length);
  check("zoomed, scrolled-up rows are still the Mac's rows", normalize(zRows.join("\n")) === normalize(zMac.join("\n")),
    `phone: ${zRows.slice(0, 3)} mac: ${zMac.slice(0, 3)}`);
  await app.send({ command: "scroll" });
  await app.send({ command: "pan", x: 0 });
  const long = "echo " + "x".repeat(70);
  await app.send({ command: "type", text: long });
  let reveal: any = null;
  check("typing brings the cursor's column into view", await until(async () => {
    const st = await app.state();
    const cursor = st?.screen?.cursor, t = st?.terminal;
    if (!cursor || !t) return false;
    const x = cursor[0] * t.cellWidth;
    reveal = { cursor, x, visibleX: t.visibleX, visibleWidth: t.visibleWidth };
    return cursor[0] > 70 && x >= t.visibleX && x + t.cellWidth <= t.visibleX + t.visibleWidth;
  }), JSON.stringify(reveal));
  await app.send({ command: "key", name: "enter" });
  await app.send({ command: "zoom", level: 1 });
  check("zooming back out fits the width again", await until(async () => {
    const t = await zoomed();
    return Math.abs(t.contentWidth - t.visibleWidth) < 1 && t.visibleX === 0;
  }), JSON.stringify(await zoomed()));
  await app.send({ command: "layout", mode: "fit" });
  check("Fit to Phone is back", await until(async () => (await app.screen()).layout === "fit"));

  // A coding agent's tab, as a chat.
  agentTab = (await driver("POST", "/tabs/new")).id;
  await sleep(1500);
  const portFile = join(mkdtempSync(join(tmpdir(), "pigeon-ios-e2e-")), "port");
  await driver("POST", "/tabs/select", { id: agentTab });
  await driver("POST", "/input/text", `bun ${join(ROOT, "scripts/remote-e2e-agent.ts")} ${portFile}`);
  await driver("POST", "/input/key", { key: "enter" });
  await until(async () => existsSync(portFile) && (await Bun.file(portFile).text()).trim() !== "");
  const agentPort = (await Bun.file(portFile).text()).trim();
  const fire = (event: string, source: string, input: unknown) =>
    fetch(`http://127.0.0.1:${agentPort}/hook`, { method: "POST", body: JSON.stringify({ event, source, input }) })
      .then((response) => response.text());
  await fire("ping", "claude-code", { hook_event_name: "SessionStart", source: "startup" });
  await app.send({ command: "open", mac: macID, tab: agentTab });
  let chat: any = null;
  const chatState = async () => (chat = (await app.state())?.chat);
  check("an agent's tab opens as a chat", await until(async () =>
    (await chatState())?.tab === agentTab && chat.mode === "chat" && chat.source === "claude-code" && chat.state === "idle"),
    JSON.stringify(chat));
  await app.send({ command: "agent-send", text: "from-iphone-$((3*3))" });
  check("a message written in the chat is typed into the agent", await until(async () =>
    (await driver("GET", `/text?id=${agentTab}`)).split("from-iphone-$((3*3))").length >= 3));
  check("…and waits as sent until the agent reports it", await until(async () =>
    (await chatState())?.outbox?.[0]?.delivered === true), JSON.stringify(chat));
  await fire("busy", "claude-code", { hook_event_name: "UserPromptSubmit", prompt: "from-iphone-$((3*3))" });
  check("the agent's report turns it into the conversation, working", await until(async () => {
    await chatState();
    return chat?.outbox?.length === 0 && chat?.exchanges?.at(-1)?.prompt === "from-iphone-$((3*3))"
      && chat?.state === "working" && typeof chat?.workingFor === "number";
  }), JSON.stringify(chat));
  await fire("idle", "claude-code", {
    hook_event_name: "Stop", last_assistant_message: "## Done\n\nThe **build** passes. See [the log](https://example.com/log).",
  });
  check("the final reply shows", await until(async () =>
    (await chatState())?.exchanges?.at(-1)?.reply?.startsWith("## Done") && chat.state === "idle"), JSON.stringify(chat));
  await $`xcrun simctl io ${device} screenshot /tmp/pigeon-ios-chat.png`.nothrow().quiet();

  // With the agent's transcript (a synthetic Claude Code one, in a test
  // folder the driver makes the transcript root), the chat is its timeline.
  transcriptBase = realpathSync(mkdtempSync(join(tmpdir(), "pigeon-ios-transcripts-")));
  const project = join(transcriptBase, "projects", "-tmp-ios-e2e");
  mkdirSync(project, { recursive: true });
  previousTranscriptRoot ??= (await driver("GET", "/mobile/transcripts")).root;
  await driver("POST", "/mobile/transcripts", { root: join(transcriptBase, "projects") });
  const transcriptSession = `ios-${crypto.randomUUID()}`;
  const transcript = join(project, `${transcriptSession}.jsonl`);
  let lastEntry: string | null = null;
  const entry = (fields: Record<string, unknown>) => {
    const uuid = crypto.randomUUID();
    appendFileSync(transcript, JSON.stringify({ ...fields, uuid, parentUuid: lastEntry, sessionId: transcriptSession }) + "\n");
    lastEntry = uuid;
  };
  const said = (block: Record<string, unknown>) =>
    entry({ type: "assistant", message: { id: "m", role: "assistant", content: [block] } });
  entry({ type: "user", turnOrigin: "human", message: { role: "user", content: "Rename the helper and run the tests" } });
  said({ type: "thinking", thinking: "", signature: "s" });
  said({ type: "tool_use", id: "toolu_e", name: "Edit", input: { file_path: "/src/util.ts", old_string: "a", new_string: "b" } });
  entry({ type: "user", toolUseResult: { filePath: "/src/util.ts", structuredPatch: [
    { oldStart: 12, oldLines: 3, newStart: 12, newLines: 3, lines: [" export function", "-  helper()", "+  formatName()", " }"] },
  ] }, message: { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_e", content: "updated" }] } });
  said({ type: "tool_use", id: "toolu_b", name: "Bash", input: { command: "bun test", description: "Run the tests" } });
  entry({ type: "user", message: { role: "user", content: [
    { type: "tool_result", tool_use_id: "toolu_b", content: "\u001b[32m✓\u001b[0m 42 pass\n 0 fail" },
  ] } });
  said({ type: "text", text: "Renamed `helper` to `formatName`; **all 42 tests pass**." });
  await fire("idle", "claude-code", { hook_event_name: "Stop", session_id: transcriptSession, transcript_path: transcript });
  const timelineKinds = () => (chat?.timeline ?? []).map((row: any) =>
    row.kind === "tool" ? `tool:${row.name}:${row.status}` : row.kind === "thoughts" ? "thoughts" : `${row.kind}`);
  check("with its transcript, the chat is the agent's timeline", await until(async () => {
    await chatState();
    return JSON.stringify(timelineKinds()) === JSON.stringify(["prompt", "thoughts", "tool:Edit:done", "tool:Bash:done", "text"]);
  }), JSON.stringify(chat?.timeline));
  const bashRow = chat.timeline.find((row: any) => row.name === "Bash");
  await app.send({ command: "agent-expand", id: bashRow.id });
  await app.send({ command: "agent-expand", id: chat.timeline.find((row: any) => row.name === "Edit").id });
  check("a tool opens up when tapped", await until(async () =>
    (await chatState())?.timeline?.find((row: any) => row.id === bashRow.id)?.expanded === true), JSON.stringify(chat?.timeline));
  await sleep(500);
  await $`xcrun simctl io ${device} screenshot /tmp/pigeon-ios-timeline.png`.nothrow().quiet();
  // Back to the hook view for the rest: a new conversation without a
  // readable transcript drops the timeline.
  await fire("idle", "claude-code", { hook_event_name: "Stop", session_id: `ios-${crypto.randomUUID()}` });
  check("without a transcript the chat falls back to the replies", await until(async () =>
    (await chatState())?.timeline?.length === 0 && chat.exchanges?.at(-1)?.reply?.startsWith("## Done")), JSON.stringify(chat));

  let held = fire("permission", "codex", { tool_name: "Bash", tool_input: { command: "make clean", description: "Clean up" } });
  check("a tool approval shows as a card", await until(async () =>
    (await chatState())?.requests?.[0]?.input === "make clean" && chat.composeProblem != null), JSON.stringify(chat));
  await $`xcrun simctl io ${device} screenshot /tmp/pigeon-ios-approval.png`.nothrow().quiet();
  await app.send({ command: "agent-decide", request: chat.requests[0].id, decision: "allow" });
  check("Allow on the card reaches the agent",
    JSON.parse(await held).hookSpecificOutput?.decision?.behavior === "allow");
  held = fire("permission", "claude-code", { tool_name: "AskUserQuestion", tool_input: { questions: [
    { question: "Which database?", header: "DB", multiSelect: false,
      options: [{ label: "Postgres", description: "relational" }, { label: "SQLite" }] },
  ] } });
  check("a question shows as a card", await until(async () => (await chatState())?.requests?.[0]?.kind === "questions"),
    JSON.stringify(chat));
  await $`xcrun simctl io ${device} screenshot /tmp/pigeon-ios-question.png`.nothrow().quiet();
  await app.send({ command: "agent-decide", request: chat.requests[0].id, decision: "answer",
                   picks: [{ options: [1] }] });
  const answered = JSON.parse(await held).hookSpecificOutput?.decision;
  check("its answer reaches the agent", answered?.updatedInput?.answers?.["Which database?"] === "SQLite",
    JSON.stringify(answered));
  await app.send({ command: "view", mode: "terminal" });
  check("the terminal view is one switch away", await until(async () => {
    const state = await app.state();
    return state?.chat?.mode === "terminal" && state?.terminal?.tab === agentTab;
  }));
  check("an agent's terminal is the Mac's grid (it draws for the Mac's width)", await until(async () =>
    (await app.screen()).tab === agentTab && (await app.screen()).layout === "grid"));
  await app.send({ command: "open", mac: macID, tab });
  await driver("POST", "/tabs/close", { id: agentTab });
  agentTab = "";

  // Background and back, with the tab open.
  await $`xcrun simctl launch ${device} com.apple.Preferences`.quiet();
  check("in the background the app lets go", await until(async () => (await newDevices())[0]?.connected === false));
  await run("echo while-away-$((9*9))");
  await sleep(500);
  await $`xcrun simctl launch ${device} ${BUNDLE} -PigeonAutomation YES`.quiet();
  check("back in front it reconnects and catches up", await until(async () =>
    /^while-away-81$/m.test((await app.screen()).text ?? ""), 15000));

  // The Mac's iPhone switch off and on.
  await driver("POST", "/mobile/enable", { enabled: false });
  check("with the Mac's switch off the app is disconnected", await until(async () =>
    (await app.state())?.macs?.[0]?.status !== "connected"));
  await run("echo while-off-$((7*7))");
  await driver("POST", "/mobile/enable", { enabled: true });
  check("switched on again it reconnects and catches up", await until(async () =>
    /^while-off-49$/m.test((await app.screen()).text ?? ""), 30000));

  // Away from the Mac's network: the Mac refuses the app on the LAN, so
  // it has to come through the relay.
  await driver("POST", "/mobile/relay", { refuseLAN: true });
  await driver("POST", "/mobile/enable", { enabled: false });
  await driver("POST", "/mobile/enable", { enabled: true });
  check("refused on the LAN, the app connects through the relay", await until(async () => {
    const m = (await app.state())?.macs?.[0];
    return m?.status === "connected" && m?.route === "relay";
  }, 30000), JSON.stringify((await app.state())?.macs?.[0]));
  await run("echo via-relay-$((8*8))");
  check("the tab mirrors through the relay", await until(async () =>
    /^via-relay-64$/m.test((await app.screen()).text ?? ""), 15000));
  await app.send({ command: "type", text: "echo typed-via-relay-$((3*4))\n" });
  check("typing from the app goes through the relay", await until(async () =>
    /^typed-via-relay-12$/m.test(await driver("GET", `/text?id=${tab}`))));
  await driver("POST", "/mobile/relay", { refuseLAN: false });

  // A real input method: an XCTest taps the on-screen pinyin keyboard's
  // keys and candidates (ios/UITests; XCTest's typeText and typeKey go
  // past input methods). The test launches the app itself, so the tab it
  // types into waits in the inbox, and it leaves the simulator on the
  // software keyboard. The composition is watched without asking for
  // state: asking runs the inbox in the app that is still up.
  {
    const { id: imeTab } = await driver("POST", "/tabs/new");
    const imeMarker = `ime-${Math.random().toString(36).slice(2, 8)}-`;
    await sleep(1200);
    await app.queue({ command: "open", mac: macID, tab: imeTab });
    let drawn: any = null;
    let testing = true;
    const watch = (async () => {
      while (testing && !drawn) {
        const composition = (await app.peek())?.terminal?.composition;
        if (composition?.text && composition.frame?.length === 4) {
          drawn = composition;
          await $`xcrun simctl io ${device} screenshot /tmp/pigeon-ios-ime.png`.nothrow().quiet();
        }
        await sleep(150);
      }
    })();
    const test = await $`xcodebuild test-without-building -project ${join(ROOT, "ios/PigeonMobile.xcodeproj")} -scheme PigeonMobile -destination ${`platform=iOS Simulator,id=${device}`} -derivedDataPath ${join(ROOT, "ios/build")} -only-testing:PigeonMobileUITests`
      // TEST_RUNNER_-prefixed variables reach the test, unprefixed.
      .env({ ...process.env, TEST_RUNNER_PIGEON_TAB: imeTab, TEST_RUNNER_PIGEON_DRIVER: DRIVER, TEST_RUNNER_PIGEON_MARKER: imeMarker }).nothrow().quiet();
    testing = false;
    await watch;
    const output = test.stdout.toString() + test.stderr.toString();
    await Bun.write("/tmp/pigeon-ios-uitest.log", output);
    // Passed, not skipped (a skip exits 0 too).
    check("a real pinyin keyboard composes on the phone and commits once to the Mac (XCTest)",
      test.exitCode === 0 && /Test Case .*testPinyin\w*\]' passed/.test(output),
      output.split("\n").filter((l) => / error: |Test Case .* failed|Skipped/.test(l)).slice(0, 8).join("\n")
        + "\n(all of it in /tmp/pigeon-ios-uitest.log)");
    check("the composition is drawn on the phone while composing (screenshot /tmp/pigeon-ios-ime.png)",
      drawn !== null, JSON.stringify(drawn));
    check("and the Mac ran the line it was typed into", await until(async () =>
      new RegExp(`^${imeMarker}你好世界$`, "m").test(await driver("GET", `/text?id=${imeTab}`))));
    await driver("POST", "/tabs/close", { id: imeTab });
  }

  // Relaunch: the paired Mac reconnects without a code.
  await app.launch();
  check("a relaunched app reconnects without a code", await until(async () =>
    (await app.state())?.macs?.[0]?.status === "connected", 15000));
  check("…directly again, and still knows the relay (it was saved)",
    (await app.state())?.macs?.[0]?.route === "direct" && (await app.state())?.macs?.[0]?.relay === relay.url,
    JSON.stringify((await app.state())?.macs?.[0]));
  await app.send({ command: "open", mac: macID, tab });
  check("and shows the tab again", await until(async () => /^while-off-49$/m.test((await app.screen()).text ?? "")));
} finally {
  if (previousTranscriptRoot) await driver("POST", "/mobile/transcripts", { root: previousTranscriptRoot });
  if (transcriptBase) rmSync(transcriptBase, { recursive: true, force: true });
  if (macID) await app.send({ command: "forget", mac: macID }).catch(() => {});
  for (const d of (await driver("GET", "/mobile/state")).devices ?? []) {
    if (!knownDevices.has(d.id)) await driver("POST", "/mobile/unpair", { id: d.id });
  }
  await driver("POST", "/mobile/pair/end");
  await driver("POST", "/tabs/close", { id: tab });
  if (agentTab) await driver("POST", "/tabs/close", { id: agentTab });
  if (!initial.enabled) await driver("POST", "/mobile/enable", { enabled: false });
  await driver("POST", "/mobile/relay", { refuseLAN: false });
  await driver("POST", "/mobile/relay", { reset: true });
  await relay.stop();
  await $`xcrun simctl terminate ${device} ${BUNDLE}`.nothrow().quiet();
}

console.log(failures === 0 ? "\nall passed" : `\n${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
