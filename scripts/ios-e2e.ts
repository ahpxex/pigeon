#!/usr/bin/env bun
// The iPhone app (ios/) end to end on the simulator, against the dev
// instance over the real link:
//
// - pairing from a code (the same flow a scanned QR starts);
// - the Mac's tab list arrives;
// - what the app draws for a tab equals the Mac's viewport, before and
//   after output (styles and wide characters included);
// - typing from the app: text, Return, paste, ctrl-C;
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
import { join } from "node:path";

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
  if (!(await Bun.file(join(project, "project.pbxproj")).exists())) {
    await $`xcodegen generate --spec ${join(ROOT, "ios/project.yml")}`.quiet();
  }
  const build = await $`xcodebuild -project ${project} -scheme PigeonMobile -destination ${`platform=iOS Simulator,id=${device}`} -derivedDataPath ${join(ROOT, "ios/build")} build`.nothrow().quiet();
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
    const name = `${Date.now()}-${String(this.sequence++).padStart(6, "0")}.json`;
    await Bun.write(join(this.dir, "inbox", name), JSON.stringify(command));
    await $`xcrun simctl spawn ${device} notifyutil -p ${BUNDLE}.automation`.quiet();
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
try {
  await app.launch();

  // Pairing.
  const { url } = await driver("POST", "/mobile/pair");
  await app.send({ command: "pair", link: url });
  let mac: any = null;
  check("the app pairs from the code", await until(async () => {
    const state = await app.state();
    mac = state?.macs?.[0];
    return String(state?.pairing).startsWith("paired") && mac?.status === "connected";
  }, 15000), JSON.stringify(mac));
  macID = mac?.id ?? "";
  const phone = (await driver("GET", "/mobile/state")).devices.find((d: any) => !knownDevices.has(d.id));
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
  check("the app's screen equals the Mac's viewport", await until(async () =>
    normalize((await app.screen()).text ?? "") === (mac1 = await macViewport())),
    `phone:\n${normalize((await app.screen()).text ?? "")}\nmac:\n${mac1}`);
  const shown = await app.screen();
  const grid = await driver("GET", "/state");
  check("the app draws the Mac's grid size", shown.cols > 20 && shown.rows > 5, JSON.stringify({ cols: shown.cols, rows: shown.rows, grid: grid.resizeIncrements }));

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

  // Relaunch: the paired Mac reconnects without a code.
  await app.launch();
  check("a relaunched app reconnects without a code", await until(async () =>
    (await app.state())?.macs?.[0]?.status === "connected", 15000));
  await app.send({ command: "open", mac: macID, tab });
  check("and shows the tab again", await until(async () => /^after-7$/m.test((await app.screen()).text ?? "")));
} finally {
  if (macID) await app.send({ command: "forget", mac: macID }).catch(() => {});
  for (const d of (await driver("GET", "/mobile/state")).devices ?? []) {
    if (!knownDevices.has(d.id)) await driver("POST", "/mobile/unpair", { id: d.id });
  }
  await driver("POST", "/mobile/pair/end");
  await driver("POST", "/tabs/close", { id: tab });
  if (!initial.enabled) await driver("POST", "/mobile/enable", { enabled: false });
  await $`xcrun simctl terminate ${device} ${BUNDLE}`.nothrow().quiet();
}

console.log(failures === 0 ? "\nall passed" : `\n${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
