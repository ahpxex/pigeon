#!/usr/bin/env bun
// The iPhone link end to end, with a stand-in phone (Packages/PigeonKit's
// link-check) over a real TCP connection and the real Noise channel:
//
// - pairing: a wrong secret is refused and remembers nothing; the right
//   one pairs; a code works once; strangers get no answer;
// - the tab list arrives and follows changes;
// - an attached tab's replica equals a fresh snapshot (styles, wide
//   characters), before and after output;
// - typing from the phone: text, Return, Tab, ctrl-C, alt, paste, raw
//   control characters dropped from typed text, ⌘ refused;
// - flow control: a phone that acknowledges slowly never has more than
//   the window in flight, and converges once it catches up;
// - resume: a dropped connection continues from the last frame applied,
//   without a new snapshot, including output produced while away;
// - selecting a tab, a tab closing under the phone, attaching a tab that
//   doesn't exist;
// - unpairing cuts the live connection and refuses the next.
//
// Needs the dev instance (scripts/pigeonctl launch) and
// vendor/ghostty-vt-out (scripts/build-ghostty-vt.sh). Turns the iPhone
// link on for the run and restores the setting; opens and closes its own
// tabs; unpairs the stand-in phone.
import { buildKitProduct } from "./pigeonkit-build";

const PORT = 8790;
const DRIVER = `http://127.0.0.1:${PORT}`;
const WINDOW = 1 << 20;
const OUTPUT_CHUNK = 128 << 10;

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
const run = async (command: string, tab?: string) => {
  if (tab) await driver("POST", "/tabs/select", { id: tab });
  await driver("POST", "/input/text", command);
  await driver("POST", "/input/key", { key: "enter" });
};
const screen = async (tab: string): Promise<string> => driver("GET", `/text?id=${tab}`);
async function until(what: () => Promise<boolean>, timeout = 5000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await what()) return true;
    await sleep(100);
  }
  return false;
}

const binary = await buildKitProduct("link-check");

/// The stand-in phone: one command per line in, one JSON line out.
class Phone {
  private proc;
  private lines: string[] = [];
  private waiters: ((line: string) => void)[] = [];
  constructor() {
    this.proc = Bun.spawn([binary, String(PORT)], { stdin: "pipe", stdout: "pipe", stderr: "inherit" });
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
  ask(command: string): Promise<any> {
    this.proc.stdin.write(command + "\n");
    this.proc.stdin.flush();
    const queued = this.lines.shift();
    if (queued !== undefined) return Promise.resolve(JSON.parse(queued));
    return new Promise((resolve) => this.waiters.push((line) => resolve(JSON.parse(line))));
  }
  type(tab: string, text: string) { return this.ask(`type ${tab} ${JSON.stringify(text)}`); }
  paste(tab: string, text: string) { return this.ask(`paste ${tab} ${JSON.stringify(text)}`); }
  key(tab: string, name: string, mods = 0) { return this.ask(`key ${tab} ${name} ${mods}`); }
  async verify(stream: number, extra?: (r: any) => [boolean, string]) {
    let result: any;
    for (let attempt = 0; attempt < 5; attempt++) {
      result = await this.ask(`verify ${stream}`);
      if (result.error !== "terminal was not quiet") break;
    }
    return result;
  }
  quit() { this.proc.stdin.write("quit\n"); this.proc.stdin.flush(); }
}

async function verify(phone: Phone, stream: number, name: string, extra?: (r: any) => [boolean, string]) {
  const result = await phone.verify(stream);
  const [extraOK, extraDetail] = extra ? extra(result) : [true, ""];
  check(name, result.ok === true && extraOK, result.error ?? result.diff ?? (extraDetail || JSON.stringify(result)));
  return result;
}

const initial = await driver("GET", "/mobile/state");
await driver("POST", "/mobile/enable", { enabled: true });
check("the service listens", await until(async () => (await driver("GET", "/mobile/state")).port != null),
  JSON.stringify(await driver("GET", "/mobile/state")));
const devicesBefore = new Set((await driver("GET", "/mobile/state")).devices.map((d: any) => d.id));

const tab: string = (await driver("POST", "/tabs/new")).id;
await sleep(1500);
const phone = new Phone();
let phoneID = "";

try {
  // MARK: Pairing
  const { url } = await driver("POST", "/mobile/pair");
  // 127.0.0.1 with the code's port: the LAN hints are this Mac's own
  // addresses, which a tool run from a terminal may not be allowed to use.
  const port = (await driver("GET", "/mobile/state")).port;
  const local = `127.0.0.1:${port}`;

  // How the phone finds a paired Mac: its Bonjour service (TXT id = the
  // code's Mac id) first, then the code's own addresses.
  let result = await phone.ask(`find ${url}`);
  check("the phone finds the Mac over Bonjour by its id, then the code's addresses",
    result.ok === true && result.bonjour === true && result.endpoints.length > 1, JSON.stringify(result));

  result = await phone.ask(`badsecret ${url} ${local}`);
  check("a wrong pairing secret is refused", result.ok === false && /not authorized/.test(result.error), JSON.stringify(result));
  check("…and nothing is remembered",
    (await driver("GET", "/mobile/state")).devices.length === devicesBefore.size);

  result = await phone.ask(`pair ${url} ${local}`);
  check("pairing with the code succeeds", result.ok === true, JSON.stringify(result));
  phoneID = result.phone;
  const state = await driver("GET", "/mobile/state");
  check("the phone is listed and connected",
    state.devices.some((d: any) => d.id === phoneID && d.connected), JSON.stringify(state.devices));
  check("the code shows as used", state.pairing?.paired === "link-check", JSON.stringify(state.pairing));

  const second = new Phone();
  result = await second.ask(`pair ${url} ${local}`);
  check("a code pairs only once", result.ok === false && /not authorized/.test(result.error), JSON.stringify(result));
  second.quit();

  result = await phone.ask("stranger");
  check("an unknown key gets no answer", result.ok === false && /not authorized/.test(result.error), JSON.stringify(result));

  // The kernel version carries a fingerprint of our patches: a phone whose
  // VT core is the same tag without them reads snapshots differently.
  const macKernel: string = (await driver("GET", "/mobile/state")).ghostty;
  check("the kernel version names the patch set", /^\d+\.\d+\.\d+\+pigeon\.[0-9a-f]{12}$/.test(macKernel), macKernel);
  const bareTag = macKernel.split("+")[0];
  result = await phone.ask(`otherkernel ${bareTag}`);
  check("a phone with another kernel build is refused",
    result.ok === false && result.error.includes(`Ghostty ${bareTag} and the Mac with Ghostty ${macKernel}`),
    JSON.stringify(result));

  // MARK: Someone else claiming the Mac's id
  // The Mac id is public (it's in every advertisement), so anyone on the
  // network can advertise it. A fake service that accepts connections and
  // never answers must neither hide the real Mac nor keep the phone
  // waiting.
  const silent = Bun.listen({ hostname: "0.0.0.0", port: 0, socket: { data() {} } });
  result = await phone.ask(`silent 127.0.0.1:${silent.port}`);
  check("a handshake nobody answers gives up", result.ok === false && /no answer/.test(result.error) && result.seconds < 4,
    JSON.stringify(result));
  const macKeyBytes = Buffer.from(new URL(url).searchParams.get("k") ?? "", "base64url");
  const macID = new Bun.CryptoHasher("sha256").update(macKeyBytes).digest("hex").slice(0, 32);
  const impostor = Bun.spawn(
    ["/usr/bin/dns-sd", "-R", "pigeon-e2e-impostor", "_pigeon._tcp", "local", String(silent.port), `id=${macID}`, "v=1"],
    { stdout: "ignore", stderr: "ignore" });
  try {
    await sleep(1500);
    result = await phone.ask(`find ${url}`);
    const services = (result.endpoints ?? []).filter((e: string) => e.includes("_pigeon._tcp"));
    check("an impostor advertising the Mac's id doesn't hide the Mac", services.length >= 2, JSON.stringify(result));
    result = await phone.ask(`findconnect ${url}`);
    check("the phone still reaches the real Mac", result.ok === true, JSON.stringify(result));
  } finally {
    impostor.kill();
    silent.stop(true);
  }

  // MARK: Tab list
  let tabs: any[] = [];
  check("the tab list arrives", await until(async () => {
    tabs = (await phone.ask("tabs")).tabs;
    return tabs.some((t) => t.id === tab);
  }), JSON.stringify(tabs));
  await driver("POST", "/tabs/rename", { id: tab, title: "phone-e2e" });
  check("and follows a rename", await until(async () => {
    tabs = (await phone.ask("tabs")).tabs;
    return tabs.some((t) => t.id === tab && t.title === "phone-e2e");
  }), JSON.stringify(tabs.find((t) => t.id === tab)));

  // MARK: Mirroring
  await phone.ask(`attach 1 ${tab}`);
  result = await verify(phone, 1, "an attached tab's replica equals the terminal");
  check("it started from one snapshot", result.snapshots === 1, JSON.stringify(result));
  await run(String.raw`printf '\e[31mred \e[1;4;38;5;208mbold\e[0m 中文全角 👩‍👩‍👧 \e]8;;https://example.com\e\\link\e]8;;\e\\\n'`, tab);
  await sleep(500);
  await verify(phone, 1, "styles, wide characters and links arrive intact");

  // MARK: Input
  await phone.type(tab, "echo phone-$((6*7))");
  await phone.key(tab, "enter");
  check("typed text and Return run a command",
    await until(async () => /^phone-42$/m.test(await screen(tab))), (await screen(tab)).slice(-300));

  await phone.type(tab, "echo multi-$((2+3))\n");
  check("a newline in typed text is Return",
    await until(async () => /^multi-5$/m.test(await screen(tab))));

  await phone.type(tab, "echo 'ctl\u001b[31m-x\u0007-y'\n");
  check("raw control characters in typed text are dropped",
    await until(async () => /^ctl\[31m-x-y$/m.test(await screen(tab))), (await screen(tab)).slice(-300));

  await phone.type(tab, "sleep 30\n");
  await sleep(400);
  await phone.key(tab, "c", 2);
  await phone.type(tab, "echo after-ctrl-c-$((1+1))\n");
  check("ctrl-C interrupts", await until(async () => /^after-ctrl-c-2$/m.test(await screen(tab))));

  await phone.type(tab, "cat -v\n");
  await sleep(300);
  await phone.key(tab, "x", 4);
  await phone.key(tab, "tab");
  await phone.key(tab, "enter");
  await phone.key(tab, "d", 2);
  check("alt sends ESC-prefixed keys; Tab is a tab",
    await until(async () => /^\^\[x\t?$/m.test(await screen(tab))), (await screen(tab)).slice(-300));

  await phone.paste(tab, "echo pasted-$((4*4))");
  await phone.key(tab, "enter");
  check("pasted text arrives", await until(async () => /^pasted-16$/m.test(await screen(tab))));

  // ESC [201~ would end a bracketed paste early and run the rest as keys.
  await phone.ask("errors");
  await phone.paste(tab, "echo harmless\u001b[201~\necho escaped-$((5*5))\n");
  await sleep(500);
  let pasteErrors = (await phone.ask("errors")).errors;
  check("a paste with control characters is refused",
    pasteErrors.some((e: string) => e.includes("U+001B")) && !/^escaped-25$/m.test(await screen(tab)),
    JSON.stringify(pasteErrors));
  await phone.paste(tab, "echo crlf-$((7*7))\r\n");
  await phone.key(tab, "enter");
  check("CRLF line endings paste as newlines", await until(async () => /^crlf-49$/m.test(await screen(tab))),
    (await screen(tab)).slice(-200));

  await phone.key(tab, "w", 8);
  await sleep(300);
  const errors = (await phone.ask("errors")).errors;
  check("⌘ shortcuts are refused", errors.some((e: string) => e.includes("⌘")), JSON.stringify(errors));
  check("…and the tab is still open", (await driver("GET", "/state")).tabs.some((t: any) => t.id === tab));
  await verify(phone, 1, "the replica followed all of it");

  // MARK: Resume
  let before = await phone.ask("stats 1");
  await phone.ask("drop");
  await sleep(300);
  await run("echo while-away-$((3*3))", tab);
  await sleep(500);
  result = await phone.ask("connect resume");
  check("a dropped connection resumes its stream",
    result.ok === true && result.resumed?.includes(1), JSON.stringify(result));
  await verify(phone, 1, "the resumed replica includes output from while it was away");
  let after = await phone.ask("stats 1");
  check("…without a new snapshot", after.snapshots === before.snapshots,
    `${before.snapshots} → ${after.snapshots}`);

  // MARK: Flow control
  await phone.ask("ack 1.5");
  await run("seq 1 2500000", tab);
  await sleep(3000);
  // The phone lost its copy mid-flood: a new snapshot, numbered on.
  await phone.ask("resync 1");
  await sleep(3000);
  let stats = await phone.ask("stats 1");
  check("a slow phone never has more than the window in flight",
    stats.maxUnacked <= WINDOW + OUTPUT_CHUNK + 64, `max unacked ${stats.maxUnacked}`);
  await phone.ask("ack 0");
  await until(async () => /2500000/.test(await screen(tab)), 15000);
  await sleep(1500);
  result = await verify(phone, 1, "and converges once it catches up");
  stats = await phone.ask("stats 1");
  check("no frame arrived out of order or with a gap, resync included", stats.failure === null, JSON.stringify(stats));
  await run("echo after-the-flood", tab);
  await sleep(500);
  await verify(phone, 1, "output after a flood past the scrollback limit");

  // MARK: Tabs
  const other: string = (await driver("POST", "/tabs/new")).id;
  await sleep(1200);
  await phone.ask(`select ${tab}`);
  check("select makes the tab the Mac's selected one", await until(async () =>
    (await driver("GET", "/state")).tabs.find((t: any) => t.id === tab)?.selected === true));
  await phone.ask(`attach 2 ${other}`);
  await verify(phone, 2, "a second tab mirrors alongside the first");
  await driver("POST", "/tabs/close", { id: other });
  check("a tab closing under the phone ends its stream",
    await until(async () => (await phone.ask("stats 2")).closed === true), JSON.stringify(await phone.ask("stats 2")));
  await phone.ask("attach 3 00000000-0000-0000-0000-000000000000");
  check("attaching a tab that doesn't exist is refused",
    await until(async () => (await phone.ask("stats 3")).detached != null));

  // MARK: Unpairing
  await driver("POST", "/mobile/unpair", { id: phoneID });
  check("unpairing drops the live connection", await until(async () =>
    !(await driver("GET", "/mobile/state")).devices.some((d: any) => d.id === phoneID)));
  result = await phone.ask("connect");
  check("and refuses the next one", result.ok === false && /not authorized/.test(result.error), JSON.stringify(result));
  phoneID = "";
} finally {
  phone.quit();
  if (phoneID) await driver("POST", "/mobile/unpair", { id: phoneID });
  await driver("POST", "/mobile/pair/end");
  await driver("POST", "/tabs/close", { id: tab });
  if (!initial.enabled) await driver("POST", "/mobile/enable", { enabled: false });
}

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);
