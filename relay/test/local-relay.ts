// The relay run locally under `wrangler dev` (workerd; nothing deployed,
// no Cloudflare account involved), for relay/test/relay-e2e.ts and the
// Mac's scripts/mobile-e2e.ts.

import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const RELAY = new URL("..", import.meta.url).pathname;

export type LocalRelay = {
  /** host:port */
  base: string;
  /** ws://host:port, the relay's address for Pigeon */
  url: string;
  log: () => string;
  /** Stop it (its rooms' connections drop) and start it again on the same port. */
  restart: () => Promise<void>;
  stop: () => Promise<void>;
};

export async function startLocalRelay(port = 18_000 + Math.floor(Math.random() * 2000)): Promise<LocalRelay> {
  if (!existsSync(join(RELAY, "node_modules/.bin/wrangler"))) {
    const install = Bun.spawnSync(["bun", "install", "--frozen-lockfile"], { cwd: RELAY, stdout: "ignore", stderr: "inherit" });
    if (install.exitCode !== 0) throw new Error("couldn't install the relay's dependencies (bun install in relay/)");
  }
  const base = `127.0.0.1:${port}`;
  const state = mkdtempSync(join(tmpdir(), "pigeon-relay-"));
  let log = "";
  let process: ReturnType<typeof Bun.spawn> | null = null;

  async function start() {
    const spawned = Bun.spawn(
      [join(RELAY, "node_modules/.bin/wrangler"), "dev", "--ip", "127.0.0.1", "--port", String(port),
        "--persist-to", state, "--show-interactive-dev-session=false"],
      { cwd: RELAY, stdout: "pipe", stderr: "pipe", env: { ...Bun.env, WRANGLER_SEND_METRICS: "false", NO_COLOR: "1" } },
    );
    process = spawned;
    for (const stream of [spawned.stdout, spawned.stderr] as ReadableStream<Uint8Array>[]) {
      (async () => { for await (const chunk of stream) log += new TextDecoder().decode(chunk); })();
    }
    const deadline = Date.now() + 30_000;
    while (Date.now() < deadline) {
      try {
        if ((await fetch(`http://${base}/`)).ok) return;
      } catch {}
      await Bun.sleep(200);
    }
    throw new Error(`the relay didn't start:\n${log}`);
  }

  async function halt() {
    if (!process) return;
    process.kill();
    await process.exited;
    process = null;
  }

  await start();
  return {
    base,
    url: `ws://${base}`,
    log: () => log,
    restart: async () => { await halt(); await start(); },
    stop: async () => { await halt(); rmSync(state, { recursive: true, force: true }); },
  };
}
