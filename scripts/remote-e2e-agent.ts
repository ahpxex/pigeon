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
//   POST /hook {event, source, input, id?, nested?} → the reporter's stdout
//   POST /kill {id}                                 → kill that running hook
//
// `nested: true` fires the hook from an agent this one runs as a tool —
// Claude Code running `claude -p`, or the Codex plugin running `codex
// exec`: a child process (this script with --run-hook) that inherits the
// tab's environment and runs the reporter as its own child.
//
//   bun scripts/remote-e2e-agent.ts <port-file>
// writes its port to <port-file> once it is listening.

import { homedir } from "node:os";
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
      const command = body.nested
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
