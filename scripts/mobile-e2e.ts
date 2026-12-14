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
// - agent sessions (scripts/remote-e2e-agent.ts stands in for the agent,
//   firing the real hooks): the conversation and state arrive and follow
//   changes; messages are typed through the same guards as the CLI
//   (refused while an approval or the agent's own prompt waits, or once
//   the agent left the foreground); approvals held while a phone is
//   paired, then allowed, denied, answered (questions, by position) and
//   sent back (plans) from the phone; turning the link off hands pending
//   requests back; a reconnecting phone gets the session again;
// - the relay (relay/, run locally under wrangler dev): the Mac takes its
//   seat while a phone is paired, codes and Welcomes name it, a phone
//   pairs, mirrors, types and resumes through it alone, a stranger gets
//   no answer through it either, the Mac takes its seat again after the
//   relay restarts, and turning the link off leaves it;
// - unpairing cuts the live connection and refuses the next.
//
// Needs the dev instance (scripts/pigeonctl launch) and
// vendor/ghostty-vt-out (scripts/build-ghostty-vt.sh). Turns the iPhone
// link on for the run and restores the setting; opens and closes its own
// tabs; unpairs the stand-in phone. The dev instance is pointed at the
// local relay before the link goes on (driver /mobile/relay, in memory),
// so it never reaches the real one.
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { buildKitProduct } from "./pigeonkit-build";
import { startLocalRelay } from "../relay/test/local-relay.ts";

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

const relay = await startLocalRelay();
const initial = await driver("GET", "/mobile/state");
await driver("POST", "/mobile/relay", { url: relay.url });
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
  check("the Mac's welcome names its relay", result.relay === relay.url, JSON.stringify(result));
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
    result = await phone.ask(`findconnect ${url}`);
    check("with the relay known too, a phone on the Mac's network connects directly",
      result.ok === true && result.route === "direct", JSON.stringify(result));
    result = await phone.ask(`findconnect ${url} nobrowse`);
    check("…also with only the code's addresses (no Bonjour, as across a VPN)",
      result.ok === true && result.route === "direct", JSON.stringify(result));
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

  // MARK: Agent sessions
  await agentSessions(phone, local);

  // MARK: The relay
  await relayPath(tab);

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
  await driver("POST", "/mobile/relay", { reset: true });
  await relay.stop();
}

/// A phone away from the Mac's network: everything through the relay.
async function relayPath(tab: string) {
  const relayState = async () => (await driver("GET", "/mobile/state")).relay;
  check("the Mac takes its seat at the relay while a phone is paired",
    await until(async () => (await relayState()).state === "seated", 10000), JSON.stringify(await relayState()));
  const { url } = await driver("POST", "/mobile/pair");
  check("the pairing code names the relay", new URL(url).searchParams.get("relay") === relay.url, url);

  const away = new Phone();
  let awayID = "";
  try {
    let result = await away.ask(`relaypair ${url}`);
    check("a phone pairs through the relay alone", result.ok === true && result.route === "relay", JSON.stringify(result));
    awayID = result.phone ?? "";
    check("…and is listed as connected", await until(async () =>
      (await driver("GET", "/mobile/state")).devices.some((d: any) => d.id === awayID && d.connected)));

    await away.ask(`attach 1 ${tab}`);
    await run("echo relayed-$((6*7))", tab);
    await sleep(500);
    await verify(away, 1, "a tab mirrors through the relay");
    await away.type(tab, "echo typed-$((40+2))-away");
    await away.key(tab, "enter");
    check("typing from the phone through the relay reaches the Mac",
      await until(async () => /typed-42-away/.test(await screen(tab))));

    result = await away.ask("relaystranger");
    check("an unknown key gets no answer through the relay either",
      result.ok === false && /not authorized/.test(result.error), JSON.stringify(result));

    await away.ask("drop");
    await sleep(300);
    await run("echo away-while-dropped-$((5*5))", tab);
    await sleep(500);
    result = await away.ask("relayconnect resume");
    check("a dropped relay connection resumes its stream",
      result.ok === true && result.route === "relay" && result.resumed?.includes(1), JSON.stringify(result));
    await verify(away, 1, "…including output from while it was away");

    await relay.restart();
    check("after the relay restarts, the Mac takes its seat again",
      await until(async () => (await relayState()).state === "seated", 20000), JSON.stringify(await relayState()));
    result = await away.ask("relayconnect resume");
    check("…and the phone reaches it again", result.ok === true && result.route === "relay", JSON.stringify(result));
    await run("echo after-relay-restart", tab);
    await sleep(500);
    await verify(away, 1, "the stream carries on after the relay restarted");

    await driver("POST", "/mobile/enable", { enabled: false });
    check("turning the link off leaves the relay", await until(async () => (await relayState()).state === null),
      JSON.stringify(await relayState()));
    result = await away.ask("relayconnect");
    check("…so a phone finds no Mac there", result.ok === false && /isn't connected to the relay/.test(result.error),
      JSON.stringify(result));
    await driver("POST", "/mobile/enable", { enabled: true });
    check("turning it back on takes the seat again",
      await until(async () => (await relayState()).state === "seated", 10000), JSON.stringify(await relayState()));
  } finally {
    away.quit();
    if (awayID) await driver("POST", "/mobile/unpair", { id: awayID });
    await driver("POST", "/mobile/pair/end");
  }
}

/// The phone's native view of a coding agent's tab, against the stand-in
/// agent (it echoes what is typed, and runs the real reporter for hooks).
async function agentSessions(phone: Phone, local: string) {
  const agentTab: string = (await driver("POST", "/tabs/new")).id;
  await sleep(1500);
  const portFile = join(mkdtempSync(join(tmpdir(), "pigeon-mobile-e2e-")), "port");
  await run(`bun ${join(import.meta.dir, "remote-e2e-agent.ts")} ${portFile}`, agentTab);
  const deadline = Date.now() + 8000;
  while (!existsSync(portFile) || !(await Bun.file(portFile).text()).trim()) {
    if (Date.now() > deadline) throw new Error("the stand-in agent didn't start");
    await sleep(100);
  }
  const agentPort = (await Bun.file(portFile).text()).trim();
  const fire = (event: string, source: string, input: unknown, mode?: string) =>
    fetch(`http://127.0.0.1:${agentPort}/hook`, { method: "POST", body: JSON.stringify({ event, source, input, mode }) })
      .then((response) => response.text());
  const view = () => phone.ask(`agent ${agentTab}`);
  const act = (action: unknown) => phone.ask(`act ${JSON.stringify(action)}`);
  const decide = (request: string, decision: unknown) => act({ decide: { request, decision } });
  // The newest request not seen before (an answered one stays in the
  // phone's view until the Mac's next update removes it).
  const seen = new Set<string>();
  const pending = async () => {
    let fresh: any;
    await until(async () => {
      fresh = ((await view()).status?.requests ?? []).find((r: any) => !seen.has(r.id));
      return fresh !== undefined;
    });
    if (fresh) seen.add(fresh.id);
    return fresh;
  };
  const parsed = (output: string) => {
    try { return JSON.parse(output).hookSpecificOutput?.decision; } catch { return undefined; }
  };

  try {
    let result = await phone.ask(`watch ${agentTab}`);
    let state: any;
    check("watching a tab gets its session at once", result.ok && await until(async () =>
      (state = await view()).updates >= 1 && state.status?.source == null), JSON.stringify(state));

    await fire("ping", "claude-code", { hook_event_name: "SessionStart", source: "startup" });
    check("the agent reporting in arrives", await until(async () =>
      (state = await view()).status?.source === "claude-code" && state.status?.state === "idle"), JSON.stringify(state));

    result = await act({ send: { tab: agentTab, text: "hello-phone-$((6*7))" } });
    check("a message from the phone is accepted", result.ok && result.refusal === null, JSON.stringify(result));
    check("…typed into the agent and entered (it echoed it)", await until(async () =>
      (await screen(agentTab)).split("hello-phone-$((6*7))").length >= 3), (await screen(agentTab)).slice(-300));

    await fire("busy", "claude-code", { hook_event_name: "UserPromptSubmit", prompt: "hello-phone-$((6*7))" });
    check("the prompt and the working state arrive", await until(async () => {
      state = await view();
      return state.status?.state === "working" && state.exchanges?.at(-1)?.prompt === "hello-phone-$((6*7))"
        && typeof state.workingFor === "number";
    }), JSON.stringify(state));
    const firstID = state.exchanges.at(-1).id;
    await fire("idle", "claude-code", {
      hook_event_name: "Stop", last_assistant_message: "Done **well**.\n\n- one\n- two",
    });
    check("the final reply arrives, on the same exchange", await until(async () => {
      state = await view();
      const last = state.exchanges?.at(-1);
      return state.status?.state === "idle" && last?.id === firstID && last?.finished
        && last?.reply === "Done **well**.\n\n- one\n- two";
    }), JSON.stringify(state));

    await transcriptTimeline(fire, view);

    // Tool approval: held while a phone is paired, decided from it.
    let held = fire("permission", "codex", {
      hook_event_name: "PermissionRequest", tool_name: "Bash",
      tool_input: { command: "rm -rf build\u001b[2K", description: "Clean the build" },
    });
    let request = await pending();
    check("a tool approval is held and shown in full, controls visible",
      request?.kind === "tool" && request.input === "rm -rf build\\u{001B}[2K"
        && request.description === "Clean the build", JSON.stringify(request));
    check("the session shows it waits", (await view()).status?.state === "awaiting_approval");
    result = await act({ send: { tab: agentTab, text: "not now" } });
    check("a message is refused while an approval waits", result.refusal?.includes("approval"), JSON.stringify(result));
    result = await decide(request.id, { allow: {} });
    check("allow from the phone", result.refusal === null, JSON.stringify(result));
    check("…reaches the agent", parsed(await held)?.behavior === "allow");
    check("…and the request is gone", await until(async () => ((await view()).status?.requests ?? []).length === 0));
    result = await decide(request.id, { allow: {} });
    check("deciding it again is refused", result.refusal?.includes("already answered"), JSON.stringify(result));

    held = fire("permission", "codex", { tool_name: "Write", tool_input: { file_path: "/etc/x" } });
    request = await pending();
    await decide(request.id, { deny: { reason: "not there" } });
    let decision = parsed(await held);
    check("deny from the phone carries the reason", decision?.behavior === "deny"
      && String(decision?.message).includes("not there"), JSON.stringify(decision));

    // Questions: answered by position; the Mac files them under the
    // questions' own text.
    const questions = [
      { question: "Color?", header: "Color", options: [{ label: "Red" }, { label: "Blue", description: "calm" }], multiSelect: false },
      { question: "Extras?", options: [{ label: "A" }, { label: "B" }, { label: "C" }], multiSelect: true },
    ];
    held = fire("permission", "claude-code", { tool_name: "AskUserQuestion", tool_input: { questions } });
    request = await pending();
    check("questions arrive as a form", request?.kind === "questions" && request.questions?.length === 2
      && request.questions[0].text === "Color?" && request.questions[0].input.choice?.options[1].description === "calm"
      && request.questions[1].input.choice?.multiSelect === true, JSON.stringify(request));
    result = await decide(request.id, { allow: {} });
    check("a bare allow doesn't answer a question", result.refusal?.includes("question"), JSON.stringify(result));
    result = await decide(request.id, { answer: { _0: [{ options: [1], custom: "", useCustom: false },
                                                       { options: [], custom: "", useCustom: false }] } });
    check("an unanswered question is refused", result.refusal?.includes("every question"), JSON.stringify(result));
    result = await decide(request.id, { answer: { _0: [{ options: [1], custom: "", useCustom: false },
                                                       { options: [0, 2], custom: "D", useCustom: true }] } });
    check("answers by position are accepted", result.refusal === null, JSON.stringify(result));
    decision = parsed(await held);
    check("…and reach the agent keyed by question text",
      decision?.behavior === "allow" && decision?.updatedInput?.answers?.["Color?"] === "Blue"
        && decision?.updatedInput?.answers?.["Extras?"] === "A, C, D", JSON.stringify(decision));

    held = fire("permission", "claude-code", {
      tool_name: "ExitPlanMode", tool_input: { plan: "# Plan\n1. Write tests\n2. Ship", planFilePath: "/tmp/plan.md" },
    });
    request = await pending();
    check("a plan arrives with its Markdown", request?.kind === "plan"
      && request.plan?.markdown === "# Plan\n1. Write tests\n2. Ship" && request.plan?.filePath === "/tmp/plan.md",
      JSON.stringify(request));
    await decide(request.id, { deny: { reason: "add a rollback step" } });
    decision = parsed(await held);
    check("sending the plan back carries what to change", decision?.behavior === "deny"
      && String(decision?.message).includes("add a rollback step"), JSON.stringify(decision));

    // The agent's own prompt (needs input) is answered in the terminal.
    await fire("attention", "claude-code", {
      hook_event_name: "Notification", notification_type: "elicitation_dialog", message: "Pick a database",
    });
    check("the agent's own prompt arrives", await until(async () =>
      (state = await view()).status?.attention === "Pick a database" && state.status?.state === "needs_input"),
      JSON.stringify(state));
    result = await act({ send: { tab: agentTab, text: "postgres" } });
    check("a message is refused while the agent waits on its own prompt",
      result.refusal?.includes("own prompt"), JSON.stringify(result));
    await fire("busy", "claude-code", { hook_event_name: "UserPromptSubmit" });
    await fire("idle", "claude-code", { hook_event_name: "Stop" });

    result = await act({ interrupt: { tab: agentTab } });
    check("interrupt from the phone", result.refusal === null, JSON.stringify(result));
    result = await act({ send: { tab: agentTab, text: "bad\u001b[201~text" } });
    check("control characters in a message are refused",
      result.refusal?.includes("U+001B") && !(await screen(agentTab)).includes("bad"), JSON.stringify(result));

    // Turning the link off hands held requests back to the agent's own
    // prompt (Remote Control off too, so nothing else holds them).
    const remote = (await driver("GET", "/remote/state")).enabled;
    if (remote) await driver("POST", "/remote/enable", { enabled: false });
    held = fire("permission", "codex", { tool_name: "Bash", tool_input: { command: "make" } });
    await pending();
    const exchangesBefore = JSON.stringify((await view()).exchanges);
    const started = Date.now();
    await driver("POST", "/mobile/enable", { enabled: false });
    check("turning the iPhone link off hands a held request back", (await held) === "" && Date.now() - started < 3000);
    const quick = Date.now();
    check("…and new requests aren't held", (await fire("permission", "codex", { tool_name: "Bash", tool_input: { command: "ls" } })) === ""
      && Date.now() - quick < 2000);
    await driver("POST", "/mobile/enable", { enabled: true });
    if (remote) await driver("POST", "/remote/enable", { enabled: true });
    await until(async () => (await driver("GET", "/mobile/state")).port != null);
    const updatesBefore = (await view()).updates;
    result = await phone.ask("connect");
    check("the phone reconnects", result.ok === true, JSON.stringify(result));
    check("…watches the tab again and gets the whole session", await until(async () => {
      state = await view();
      return state.updates > updatesBefore && JSON.stringify(state.exchanges) === exchangesBefore
        && (state.status?.requests ?? []).length === 0;
    }), JSON.stringify(state));

    await phone.ask(`unwatch ${agentTab}`);
    const quiet = (await view()).updates;
    await fire("busy", "claude-code", { hook_event_name: "UserPromptSubmit", prompt: "after unwatch" });
    await sleep(600);
    check("after unwatching, nothing more arrives", (await view()).updates === quiet);
    await fire("idle", "claude-code", { hook_event_name: "Stop" });

    // The agent dies without a final hook: the shell is in front again.
    await phone.key(agentTab, "c", 2);
    await sleep(800);
    result = await act({ send: { tab: agentTab, text: "echo SHOULD-NOT-RUN" } });
    check("once the agent left the foreground, messages are refused",
      result.refusal?.includes("isn't the program in front") && !/^SHOULD-NOT-RUN$/m.test(await screen(agentTab)),
      JSON.stringify(result));
  } finally {
    await driver("POST", "/tabs/close", { id: agentTab });
  }
}

/// The timeline read from the agent's transcript (a synthetic Claude Code
/// one, in a test directory the driver makes the transcript root).
async function transcriptTimeline(
  fire: (event: string, source: string, input: unknown, mode?: string) => Promise<string>,
  view: () => Promise<any>,
) {
  const base = realpathSync(mkdtempSync(join(tmpdir(), "pigeon-transcripts-")));
  const root = join(base, "projects");
  const project = join(root, "-tmp-e2e");
  mkdirSync(project, { recursive: true });
  const session = `e2e-${crypto.randomUUID()}`;
  const path = join(project, `${session}.jsonl`);
  let last: string | null = null;
  const entry = (fields: Record<string, unknown>, parent: string | null = last) => {
    const uuid = crypto.randomUUID();
    appendFileSync(path, JSON.stringify({ ...fields, uuid, parentUuid: parent, sessionId: session }) + "\n");
    last = uuid;
    return uuid;
  };
  const prompt = (text: string, parent: string | null = last) =>
    entry({ type: "user", turnOrigin: "human", message: { role: "user", content: text } }, parent);
  const kinds = (timeline: any[]) => (timeline ?? []).map((item) => {
    const c = item.content;
    return c.t === "tool" ? `tool:${c.tool.name}:${c.tool.status}` : c.t === "thinking" ? "thinking" : `${c.t}:${c.text}`;
  });
  const sessions = async () => Object.values((await driver("GET", "/mobile/transcripts")).sessions);
  const report = (id: string, transcript: string) =>
    fire("idle", "claude-code", { hook_event_name: "Stop", session_id: id, transcript_path: transcript });
  let state: any;
  const previousRoot = (await driver("GET", "/mobile/transcripts")).root;
  await driver("POST", "/mobile/transcripts", { root });
  try {
    // A path outside the transcript root isn't read, even named right.
    const outside = join(base, `${session}.jsonl`);
    await Bun.write(outside, "");
    await report(session, outside);
    check("a transcript outside the agent's transcript folder isn't read", !(await sessions()).includes(outside));

    const first = prompt("tidy up the folder");
    entry({ type: "attachment", attachment: { type: "hook_success", content: "context, not conversation" } });
    entry({ type: "assistant", message: { id: "m1", role: "assistant", content: [
      { type: "tool_use", id: "toolu_1", name: "Bash", input: { command: "ls -la\u202e", description: "List files" } },
    ] } });
    await report(session, path);
    check("the session's own transcript is taken", (await sessions()).includes(path));
    check("its timeline reaches the phone", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline)) === JSON.stringify(["prompt:tidy up the folder", "tool:Bash:running"])),
      JSON.stringify(state?.timeline));
    check("…with the command's invisible characters spelled out",
      state.timeline?.[1]?.content?.tool?.summary === "ls -la\\u{202E}", JSON.stringify(state.timeline?.[1]));

    // What the agent appends arrives as it's written, no hook needed.
    entry({ type: "user", message: { role: "user", content: [
      { type: "tool_result", tool_use_id: "toolu_1", content: "\u001b[1mbold\u001b[0m\nnotes.txt", is_error: false },
    ] } });
    const reply = entry({ type: "assistant", message: { id: "m2", role: "assistant", content: [{ type: "text", text: "Two **files**." }] } });
    check("the tool's result and the reply follow", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline))
        === JSON.stringify(["prompt:tidy up the folder", "tool:Bash:done", "text:Two **files**."])),
      JSON.stringify(state?.timeline));
    check("…the output without terminal escapes", state.timeline?.[1]?.content?.tool?.output?.head === "bold\nnotes.txt",
      JSON.stringify(state.timeline?.[1]));

    // Rewound to the first prompt: what came after leaves the timeline.
    prompt("actually, just count them", first);
    check("a rewind replaces what came after", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline))
        === JSON.stringify(["prompt:tidy up the folder", "prompt:actually, just count them"])),
      JSON.stringify(state?.timeline));
    void reply;

    // Another conversation whose transcript can't be read: the old
    // one's timeline is dropped, not left showing.
    await report(`e2e-${crypto.randomUUID()}`, "/etc/hosts");
    check("a new conversation drops the old timeline", await until(async () =>
      ((state = await view()).timeline ?? []).length === 0), JSON.stringify(state?.timeline));

    // Codex: its rollout, under its own sessions folder, read by its
    // own reader (no parent links; items as Codex shows them).
    const codexRoot = join(base, "sessions");
    const day = join(codexRoot, "2026", "12", "14");
    mkdirSync(day, { recursive: true });
    const thread = crypto.randomUUID();
    const rollout = join(day, `rollout-2026-12-14T15-00-00-${thread}.jsonl`);
    const line = (entry: unknown) => appendFileSync(rollout, JSON.stringify(entry) + "\n");
    const item = (item: Record<string, unknown>) =>
      line({ type: "event_msg", payload: { type: "item_completed", turn_id: "t1", item } });
    line({ type: "session_meta", payload: { id: thread } });
    item({ type: "UserMessage", id: "u1", content: [{ type: "text", text: "count the files" }] });
    line({ type: "response_item", payload: { type: "function_call", name: "exec", arguments: "{}" } });
    item({ type: "CommandExecution", id: "c1", command: ["/bin/zsh", "-lc", "ls | wc -l"], status: "completed",
           aggregated_output: "2\n", exit_code: 0 });
    const kept = Bun.file(rollout).size;
    // Until Codex's root points here, the rollout is outside it.
    await fire("idle", "codex", { hook_event_name: "Stop", session_id: thread, transcript_path: rollout });
    check("a rollout outside Codex's sessions folder isn't read", !(await sessions()).includes(rollout));
    await driver("POST", "/mobile/transcripts", { agent: "codex", root: codexRoot });
    await fire("idle", "codex", { hook_event_name: "Stop", session_id: thread, transcript_path: rollout });
    check("the Codex session's rollout is taken", (await sessions()).includes(rollout));
    check("its timeline reaches the phone", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline)) === JSON.stringify(["prompt:count the files", "tool:Shell:done"])),
      JSON.stringify(state?.timeline));
    item({ type: "AgentMessage", id: "a1", content: [{ type: "Text", text: "Two." }], phase: "final_answer" });
    check("what Codex appends follows", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline))
        === JSON.stringify(["prompt:count the files", "tool:Shell:done", "text:Two."])),
      JSON.stringify(state?.timeline));

    // Rewound: the same session goes on in a new rollout (another day's
    // folder, here) that keeps the first part of the old one.
    const nextDay = join(codexRoot, "2026", "12", "15");
    mkdirSync(nextDay, { recursive: true });
    const fork = join(nextDay, `rollout-2026-12-15T09-00-00-${thread}_${crypto.randomUUID()}.jsonl`);
    appendFileSync(fork, JSON.stringify({ type: "session_meta", payload: { id: thread,
      history_base: { thread_id: thread, end_byte_offset: kept } } }) + "\n");
    appendFileSync(fork, JSON.stringify({ type: "event_msg", payload: { type: "item_completed", turn_id: "t2",
      item: { type: "UserMessage", id: "u2", content: [{ type: "text", text: "count them again" }] } } }) + "\n");
    await fire("idle", "codex", { hook_event_name: "Stop", session_id: thread, transcript_path: fork });
    check("a rewind's rollout is taken for the same session", (await sessions()).includes(fork));
    check("…shown after the part it keeps, without what was rewound", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline))
        === JSON.stringify(["prompt:count the files", "tool:Shell:done", "prompt:count them again"])),
      JSON.stringify(state?.timeline));

    // pi: its extension reports from pi itself. In a directory pi has
    // never been used in, the folder for the session's file is made with
    // the first message, after the run was reported; the extension says
    // so once the file is there.
    const piRoot = join(base, "pi-sessions");
    mkdirSync(piRoot, { recursive: true });
    await driver("POST", "/mobile/transcripts", { agent: "pi", root: piRoot });
    const piSession = crypto.randomUUID();
    const piFolder = join(piRoot, "--tmp-e2e--");
    const piFile = join(piFolder, `2026-12-14T08-30-00-123Z_${piSession}.jsonl`);
    const pi = (event: string, fields: Record<string, unknown> = {}) =>
      fire(event, "pi", { session_id: piSession, transcript_path: piFile, ...fields }, "direct");
    check("pi's run is reported", (await pi("busy", { prompt: "fix the typo" })) === "200");
    check("…its file's folder isn't there yet, so it isn't taken", !(await sessions()).includes(piFile));
    let piLast: string | null = null;
    const piEntry = (fields: Record<string, unknown>) => {
      const id = crypto.randomUUID().slice(0, 8);
      appendFileSync(piFile, JSON.stringify({ ...fields, id, parentId: piLast, timestamp: "2026-12-14T08:30:00.000Z" }) + "\n");
      piLast = id;
    };
    mkdirSync(piFolder);
    appendFileSync(piFile, JSON.stringify({ type: "session", version: 3, id: piSession, cwd: "/tmp/e2e" }) + "\n");
    piEntry({ type: "message", message: { role: "user", content: "fix the typo" } });
    check("the file's arrival is reported", (await pi("transcript")) === "200");
    check("…and then it's taken", (await sessions()).includes(piFile));
    check("pi's timeline reaches the phone", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline)) === JSON.stringify(["prompt:fix the typo"])),
      JSON.stringify(state?.timeline));
    piEntry({ type: "message", message: { role: "assistant", stopReason: "toolUse", content: [
      { type: "toolCall", id: "call_1", name: "edit", arguments: { path: "a.txt", edits: [] } },
    ] } });
    piEntry({ type: "message", message: { role: "toolResult", toolCallId: "call_1", toolName: "edit", isError: false,
      content: [{ type: "text", text: "Successfully replaced 1 block(s)." }],
      details: { patch: "--- a.txt\n+++ a.txt\n@@ -1,1 +1,1 @@\n-teh\n+the\n" } } });
    check("what pi appends follows, an edit as its diff", await until(async () =>
      JSON.stringify(kinds((state = await view()).timeline)) === JSON.stringify(["prompt:fix the typo", "tool:edit:done"])
        && JSON.stringify(state.timeline[1].content.tool.diff?.[0]?.lines) === JSON.stringify(["-teh", "+the"])),
      JSON.stringify(state?.timeline));
  } finally {
    await driver("POST", "/mobile/transcripts", { agent: "pi", root: null });
    await driver("POST", "/mobile/transcripts", { agent: "codex", root: null });
    await driver("POST", "/mobile/transcripts", { root: previousRoot });
    rmSync(base, { recursive: true, force: true });
  }
}

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);
