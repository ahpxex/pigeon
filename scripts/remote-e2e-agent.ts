#!/usr/bin/env bun
// Stand-in coding agent for scripts/remote-e2e.ts. Runs inside a Pigeon
// tab, like a real agent:
//   - echoes every line typed into it (so `pigeon send` is observable)
//   - fires hooks the way Claude Code / Codex do: the installed reporter
//     script runs as a child of this process, with this tab's PIGEON_*
//     environment, so Pigeon sees the hook come from the job that owns
//     the terminal (or, run in the background, from one that doesn't)
//
// The test drives it over localhost HTTP:
//   POST /hook {event, source, input, id?, mode?} → the reporter's stdout
//   POST /kill {id}                               → kill that running hook
//
// `mode: "direct"` reports the way pi's extension does: from this process
// itself, straight to Pigeon (no reporter script, so any event name).
//
// `mode: "nested"` fires the hook from an agent this one runs as a tool —
// Claude Code running `claude -p`: a child process (this script with
// --run-hook) that inherits the tab's environment and runs the reporter
// as its own child.
// `mode: "orphan"` fires it from a process this one started detached and
// that has outlived its parent — the Codex plugin's broker, whose Codex
// runs hooks with the tab's environment from under launchd.
//
//   bun scripts/remote-e2e-agent.ts <port-file>
// writes its port to <port-file> once it is listening.

import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

const REPORTER = join(homedir(), ".config/pigeon/hooks/pigeon-activity");

// The nested agent: run the reporter with this process's stdin.
if (process.argv[2] === "--run-hook") {
  const child = Bun.spawn([REPORTER, process.argv[3], process.argv[4]], {
    stdin: "inherit",
    stdout: "inherit",
  });
  process.exit(await child.exited);
}

// The detached one: start the runner detached, and exit so it's orphaned.
if (process.argv[2] === "--orphan-hook") {
  const { spawn } = await import("node:child_process");
  spawn(process.execPath, [import.meta.path, "--orphaned", ...process.argv.slice(3)], {
    detached: true,
    stdio: "ignore",
  }).unref();
  process.exit(0);
}
// …which waits until launchd has adopted it, runs the reporter, and
// leaves its output in <out>.done.
if (process.argv[2] === "--orphaned") {
  const [event, source, input, out] = process.argv.slice(3);
  const { default: proc } = await import("node:process");
  for (let i = 0; i < 100 && proc.ppid !== 1; i++) await Bun.sleep(20);
  const child = Bun.spawn([REPORTER, event, source], { stdin: Bun.file(input), stdout: "pipe" });
  await child.exited;
  await Bun.write(out, await new Response(child.stdout).text());
  const { renameSync } = await import("node:fs");
  renameSync(out, out + ".done");
  process.exit(0);
}

const portFile = process.argv[2];
if (!portFile) {
  console.error("usage: remote-e2e-agent.ts <port-file>");
  process.exit(2);
}
const running = new Map<string, ReturnType<typeof Bun.spawn>>();

const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  async fetch(request) {
    const url = new URL(request.url);
    const body = (await request.json().catch(() => ({}))) as Record<string, any>;
    if (url.pathname === "/hook") {
      if (body.mode === "direct") {
        const env = process.env;
        const response = await fetch(`http://127.0.0.1:${env.PIGEON_AGENT_PORT}/activity`, {
          method: "POST",
          headers: {
            Authorization: `Bearer ${env.PIGEON_AGENT_TOKEN}`,
            "X-Pigeon-Surface": env.PIGEON_SURFACE_ID ?? "",
            "X-Pigeon-Reporter": String(process.pid),
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ ...(body.input ?? {}), event: body.event, source: body.source }),
        }).catch(() => undefined);
        return new Response(String(response?.status ?? 0));
      }
      if (body.mode === "orphan") {
        const dir = mkdtempSync(join(tmpdir(), "pigeon-orphan-"));
        const input = join(dir, "input.json");
        const out = join(dir, "out");
        await Bun.write(input, JSON.stringify(body.input ?? {}));
        await Bun.spawn([process.execPath, import.meta.path, "--orphan-hook",
          String(body.event), String(body.source), input, out]).exited;
        for (let i = 0; i < 250 && !existsSync(out + ".done"); i++) await Bun.sleep(20);
        const text = existsSync(out + ".done") ? await Bun.file(out + ".done").text() : "";
        rmSync(dir, { recursive: true, force: true });
        return new Response(text);
      }
      const command = body.mode === "nested"
        ? [process.execPath, import.meta.path, "--run-hook", String(body.event), String(body.source)]
        : [REPORTER, String(body.event), String(body.source)];
      const child = Bun.spawn(command, {
        stdin: new Blob([JSON.stringify(body.input ?? {})]),
        stdout: "pipe",
      });
      const id = String(body.id ?? crypto.randomUUID());
      running.set(id, child);
      await child.exited;
      running.delete(id);
      return new Response(await new Response(child.stdout).text());
    }
    if (url.pathname === "/kill") {
      running.get(String(body.id))?.kill();
      return new Response("");
    }
    return new Response("not found", { status: 404 });
  },
});
await Bun.write(portFile, String(server.port));

// Echo typed lines like `cat`. Started with stdin at EOF (in the
// background, `< /dev/null`) it just keeps serving hooks.
for await (const line of console) {
  console.log(line);
}
