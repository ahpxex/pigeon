#!/usr/bin/env bun
// Tests scripts/pigeon-integration.zsh — the shell side of the terminal
// agent — in a real interactive zsh on a pty, against a stand-in
// AgentServer. No app, no LLM, no user dotfiles: zsh runs with -d (no
// /etc rc files) and a temporary ZDOTDIR whose .zshrc sources the
// integration, plus a few stand-ins for what user configs do (a plugin
// that wraps accept-line, a preexec hook, auto_cd, a suffix alias).
//
// What it pins down: a sentence typed at the prompt reaches /ask byte for
// byte (?, >, ', ;, |, $(…), `…` included) and nothing in it is parsed or
// run; the line stays on screen and in history as typed; preexec hooks
// still see it; Ctrl+C cancels; the y/N confirmation still reads the
// terminal. And the other way round: every line that is a command —
// including ones the old heuristic got wrong — runs exactly as before.
// Also: `codex` gets --no-daemon exactly when it would attach to Codex's
// shared background server (a stand-in codex records its argv).
//
//   bun scripts/zsh-integration-test.ts

import { mkdtempSync, mkdirSync, writeFileSync, existsSync, readFileSync, rmSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const integration = resolve(import.meta.dir, "pigeon-integration.zsh");
const root = realpathSync(mkdtempSync(join(tmpdir(), "pigeon-zsh-")));
const work = join(root, "work");
mkdirSync(work);
mkdirSync(join(work, "a-directory-with-a-long-name"));
// A stand-in codex: records the arguments it was run with.
const bin = join(root, "bin");
mkdirSync(bin);
const codexLog = join(work, "codex.log");
writeFileSync(join(bin, "codex"), `#!/bin/sh\nprintf 'ARGV:%s\\n' "$*" >> ${codexLog}\n`, { mode: 0o755 });

// --- stand-in AgentServer ---------------------------------------------------
const asks: string[] = [];
const confirms: string[] = [];
let aborted = 0;
const SLOW = "一个很慢的问题";
const CONFIRM = "一个需要确认的问题";
const server = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  async fetch(req) {
    const url = new URL(req.url);
    if (req.headers.get("authorization") !== "Bearer test-token") return new Response("", { status: 403 });
    if (url.pathname === "/confirm") {
      confirms.push(await req.text());
      return new Response("");
    }
    const body = await req.text();
    asks.push(body);
    if (body === SLOW) {
      req.signal.addEventListener("abort", () => aborted++);
      const stream = new ReadableStream({
        async start(c) {
          c.enqueue(new TextEncoder().encode("first line\n"));
          await Bun.sleep(30_000);
          c.close();
        },
      });
      return new Response(stream);
    }
    if (body === CONFIRM) {
      return new Response("\u0001PIGEON_CONFIRM\u0001c-1\u0001将会做某事\nafter-confirm\n");
    }
    return new Response(`ANSWER<${body}>\n`);
  },
});

// --- the shell ----------------------------------------------------------------
writeFileSync(join(root, ".zshrc"), `
HISTSIZE=200
# The usual way to give codex default flags; defined before the
# integration's codex function, which must not expand it.
alias codex='codex --yolo'
PS1='<P> '
setopt auto_cd
alias -s pigeontest='print -r -- SUFFIX-ALIAS'
ECHO=echo
long-named-command-for-test() { print -r -- RAN-LONG-COMMAND }
# A plugin that wraps accept-line (zsh-syntax-highlighting, autosuggestions
# do), installed before the integration's first-precmd hook.
_t_wrap() { print -r -- "WRAP:$BUFFER" >> ${work}/wrap.log; zle .accept-line }
zle -N accept-line _t_wrap
_t_preexec() { print -r -- "PREEXEC:$1" >> ${work}/preexec.log }
preexec_functions+=(_t_preexec)
source ${integration}
# A precmd hook after ours (Ghostty's end-of-command mark is one).
_t_precmd() { print -r -- PRECMD >> ${work}/precmd.log }
precmd_functions+=(_t_precmd)
`);

let screen = "";
const shell = Bun.spawn(["zsh", "-d", "-i"], {
  cwd: work,
  env: {
    PATH: `${bin}:/usr/bin:/bin:/usr/sbin:/sbin`,
    HOME: root,
    ZDOTDIR: root,
    TERM: "xterm-256color",
    LANG: "en_US.UTF-8",
    PIGEON_AGENT_PORT: String(server.port),
    PIGEON_AGENT_TOKEN: "test-token",
    PIGEON_SURFACE_ID: "test-surface",
    PIGEON_CODEX_NO_DAEMON: "1",
  },
  terminal: {
    cols: 160,
    rows: 50,
    data(_t: unknown, chunk: Uint8Array) {
      screen += new TextDecoder().decode(chunk);
    },
  },
} as any);
const tty = (shell as any).terminal as { write(s: string): void };

const prompts = () => screen.split("<P> ").length - 1;
async function until<T>(what: string, check: () => T | undefined | false, ms = 5000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = check();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}\n--- screen tail ---\n${screen.slice(-1500)}`);
    await Bun.sleep(30);
  }
}
/** Type a line, press Enter, wait for the next prompt. */
async function enter(line: string) {
  const before = prompts();
  tty.write(line + "\r");
  await until(`prompt after ${JSON.stringify(line)}`, () => prompts() > before);
}

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}${ok || !detail ? "" : `\n      ${detail}`}`);
  if (!ok) failures++;
}

try {
  await until("first prompt", () => prompts() >= 1);
  await enter("print -r -- installed:$widgets[accept-line]:$precmd_functions[1]");
  check("Enter hook installed, dispatch runs first among precmd hooks",
    screen.includes("installed:user:_pigeon_accept_line:_pigeon_run_pending_prompt"));

  // --- sentences reach the agent verbatim, nothing in them runs -----------
  const sentences = [
    "这条报错什么意思?",
    "列出文件 > 结果",
    "what's this error",
    "这是啥; 那是啥 | 还有 & 这个",
    "解释一下 * 和 ? 还有 [abc] ! # ~ 这些符号",
    "查一下 $HOME 和 $(touch pwned-subst) 还有 `touch pwned-backtick`",
    "3000端口是啥",
  ];
  for (const s of sentences) {
    const n = asks.length;
    await enter(s);
    const got = asks.slice(n);
    check(`sentence reaches /ask verbatim: ${s}`, got.length === 1 && got[0] === s, `got ${JSON.stringify(got)}`);
  }
  check("redirection in a sentence writes no file", !existsSync(join(work, "结果")));
  check("$(…) and `…` in a sentence never run",
    !existsSync(join(work, "pwned-subst")) && !existsSync(join(work, "pwned-backtick")));
  check("the answer is printed", screen.includes("ANSWER<这条报错什么意思?>"));
  // zle ends an accepted line by leaving bracketed-paste mode (?2004l);
  // a rewritten buffer would be redrawn (cursor moves, new text) between
  // the typed text and that.
  check("the line stays on screen as typed (not redrawn on Enter)",
    sentences.every((s) => screen.includes(s + "\x1b[?2004l")) && !screen.slice(screen.indexOf(sentences[0])).includes("_pigeon"));
  check("no shell errors for sentences",
    !screen.includes("no matches found") && !screen.includes("quote>") && !screen.includes("parse error"));

  await enter(`print -r -- "\${history[$((HISTCMD-1))]}" >| ${work}/last-history.txt`);
  check("history holds the sentence as typed",
    readFileSync(join(work, "last-history.txt"), "utf8").trim() === "3000端口是啥");
  const preexec = readFileSync(join(work, "preexec.log"), "utf8");
  check("preexec hooks still see the sentence", preexec.includes("PREEXEC:这条报错什么意思?"));
  const wraps = readFileSync(join(work, "wrap.log"), "utf8");
  check("a plugin's accept-line wrapper still runs (with an empty line for sentences)",
    wraps.includes("WRAP:\n") && wraps.includes("WRAP:print -r --"));

  // --- commands run exactly as before -------------------------------------
  const commands: [string, () => boolean][] = [
    ["echo hi > out.txt", () => readFileSync(join(work, "out.txt"), "utf8") === "hi\n"],
    ["long-named-command-for-test", () => screen.includes("RAN-LONG-COMMAND")],
    ["FOO=from-env-prefix printenv FOO", () => screen.includes("\nfrom-env-prefix")],
    ["$ECHO from-a-variable", () => screen.includes("\nfrom-a-variable")],
    ["note.pigeontest", () => screen.includes("SUFFIX-ALIAS note.pigeontest")],
    ["./no-such-script.sh", () => screen.includes("no such file or directory: ./no-such-script.sh")],
    ["gti", () => screen.includes("command not found: gti")],
    ["(print -r -- from-a-subshell)", () => screen.includes("\nfrom-a-subshell")],
    ["greet-for-test() { print -r -- GREETED }", () => true],
    ["greet-for-test", () => screen.includes("\nGREETED")],
    ["%1", () => screen.includes("no such job")],
    ["^nothing-like-this^other", () => screen.includes("substitution failed")],
  ];
  for (const [cmd, ran] of commands) {
    const n = asks.length;
    await enter(cmd);
    check(`command runs, agent not asked: ${cmd}`, asks.length === n && ran(), `asks: ${JSON.stringify(asks.slice(n))}`);
  }
  {
    const n = asks.length;
    await enter("a-directory-with-a-long-name");
    await enter("print -r -- cwd:$PWD:");
    check("auto_cd directory name changes directory, agent not asked",
      asks.length === n && screen.includes(`cwd:${work}/a-directory-with-a-long-name:`));
    await enter("cd ..");
  }

  // --- codex runs without its shared background server ---------------------
  {
    const runs: [string, string][] = [
      ["codex", "--no-daemon --yolo"],
      ["codex fix the failing test", "--no-daemon --yolo fix the failing test"],
      ["codex resume --last", "--no-daemon --yolo resume --last"],
      ["codex -m o3 fork", "--no-daemon --yolo -m o3 fork"],
      ["codex --model=o3 -C /tmp agents", "--no-daemon --yolo --model=o3 -C /tmp agents"],
      ["codex -c model=o3 exec hi", "--yolo -c model=o3 exec hi"],
      ["codex e hi", "--yolo e hi"],
      ["codex queue abc next", "--yolo queue abc next"],
      ["codex --remote ws://127.0.0.1:1", "--yolo --remote ws://127.0.0.1:1"],
      ["codex --no-daemon", "--yolo --no-daemon"],
      ["codex -- resume", "--no-daemon --yolo -- resume"],
      ["codex -i shot.png explain this", "--no-daemon --yolo -i shot.png explain this"],
      ["command codex resume", "resume"],
    ];
    for (const [line, argv] of runs) {
      const n = asks.length;
      const before = existsSync(codexLog) ? readFileSync(codexLog, "utf8") : "";
      await enter(line);
      const got = readFileSync(codexLog, "utf8").slice(before.length).trim();
      check(`codex argv: ${line}`, asks.length === n && got === `ARGV:${argv}`, got);
    }
    const before = readFileSync(codexLog, "utf8");
    await enter("PIGEON_CODEX_NO_DAEMON= zsh -i -c 'codex resume'");
    const off = readFileSync(codexLog, "utf8").slice(before.length).trim();
    check("with the setting off, codex runs as typed", off === "ARGV:--yolo resume", off);
  }

  // --- continuation lines fall back to command_not_found_handler ----------
  {
    const n = asks.length;
    tty.write("for i in 1 2; do\r");
    await Bun.sleep(300);
    tty.write("这是第 $i 个\r");
    await Bun.sleep(300);
    await enter("done");
    check("inside a for> continuation the parsed line still reaches the agent via the fallback",
      JSON.stringify(asks.slice(n)) === JSON.stringify(["这是第 1 个", "这是第 2 个"]),
      `got ${JSON.stringify(asks.slice(n))}`);
  }

  // --- confirmation reads y/N from the terminal ---------------------------
  {
    const before = prompts();
    tty.write(CONFIRM + "\r");
    await until("confirmation prompt", () => screen.includes("将会做某事 — allow? [y/N]"));
    tty.write("y");
    await until("prompt after confirmation", () => prompts() > before);
    check("y/N answer is read and posted to /confirm",
      confirms.length === 1 && JSON.parse(confirms[0]).allow === true && JSON.parse(confirms[0]).id === "c-1",
      JSON.stringify(confirms));
    check("stream continues after the confirmation", screen.includes("after-confirm"));
  }

  // --- Ctrl+C cancels ------------------------------------------------------
  // The agent runs from a precmd hook, not as a job: Ctrl+Z must not stop
  // curl (the shell would wait on it forever), Ctrl+C cancels.
  {
    const precmds = () => readFileSync(join(work, "precmd.log"), "utf8").split("\n").length;
    const before = prompts();
    const precmdsBefore = precmds();
    tty.write(SLOW + "\r");
    await until("first streamed line", () => screen.includes("first line"));
    tty.write("\x1a");
    await Bun.sleep(800);
    check("Ctrl+Z while the answer streams does nothing", prompts() === before && aborted === 0);
    tty.write("\x03");
    const back = await until("prompt after Ctrl+C", () => prompts() > before, 3000).catch(() => false);
    await until("server saw the client go away", () => aborted > 0, 3000).catch(() => undefined);
    check("Ctrl+C returns to the prompt and drops the connection", !!back && aborted > 0);
    // The interrupted precmd hook must not take the later ones down with
    // it: Ghostty's end-of-command mark runs there.
    check("later precmd hooks still run after Ctrl+C", precmds() > precmdsBefore);
    await enter("print -r -- still-alive");
    check("the shell works after Ctrl+C", screen.includes("\nstill-alive"));
  }
} catch (e) {
  failures++;
  console.log(`FAIL  ${(e as Error).message}`);
} finally {
  tty.write("exit\r");
  await Promise.race([shell.exited, Bun.sleep(1500)]);
  shell.kill(9);
  server.stop(true);
  rmSync(root, { recursive: true, force: true });
}

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);
