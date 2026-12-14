// End-to-end test of the relay: runs it under `wrangler dev` (workerd,
// locally — nothing is deployed and no Cloudflare account is touched) and
// talks to it the way the Mac and the phones do.
//
//   bun test/relay-e2e.ts            (from relay/)

import { createHash, createHmac, diffieHellman, generateKeyPairSync, createPublicKey, type KeyObject } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const here = new URL("..", import.meta.url).pathname;
const port = 18_000 + Math.floor(Math.random() * 2000);
const base = `127.0.0.1:${port}`;
let failures = 0;

function check(ok: boolean, what: string) {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures++;
}

// MARK: The relay under wrangler dev

const state = mkdtempSync(join(tmpdir(), "pigeon-relay-"));
const relay = Bun.spawn(
  [join(here, "node_modules/.bin/wrangler"), "dev", "--ip", "127.0.0.1", "--port", String(port), "--persist-to", state, "--show-interactive-dev-session=false"],
  { cwd: here, stdout: "pipe", stderr: "pipe", env: { ...process.env, WRANGLER_SEND_METRICS: "false", NO_COLOR: "1" } },
);
let relayLog = "";
async function drain(stream: ReadableStream<Uint8Array>) {
  for await (const chunk of stream) relayLog += new TextDecoder().decode(chunk);
}
drain(relay.stdout);
drain(relay.stderr);

async function waitForRelay() {
  const deadline = Date.now() + 30_000;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(`http://${base}/`);
      if (response.ok) return;
    } catch {}
    await Bun.sleep(200);
  }
  throw new Error(`the relay didn't start:\n${relayLog}`);
}

// MARK: Clients

type Message = string | Uint8Array;
let clients = 0;

/** A minimal RFC 6455 client over a raw TCP socket. It treats a close
 *  frame as the end of the connection — as Pigeon's own clients do —
 *  instead of waiting for the server to drop TCP: locally, workerd takes
 *  ten seconds to do that for a hibernatable socket the room closed
 *  outside that socket's own message event (the close frame itself
 *  arrives at once), and the WebSocket in Bun and Node only reports the
 *  close after TCP ends. */
class Client {
  messages: Message[] = [];
  closed: { code: number; reason: string } | null = null;
  private socket: Awaited<ReturnType<typeof Bun.connect>> | null = null;
  private upgraded = false;
  private pending: Uint8Array[] = [];
  private buffer = new Uint8Array(0);
  private fragments: { opcode: number; parts: Uint8Array[] } | null = null;
  private wake = () => {};

  /** `address` is the client address the relay sees (CF-Connecting-IP,
   *  which Cloudflare sets in production); each client gets its own by
   *  default, as phones out in the world would. */
  constructor(path: string, address = `10.0.${Math.floor(++clients / 250)}.${clients % 250}`) {
    const key = Buffer.from(crypto.getRandomValues(new Uint8Array(16))).toString("base64");
    const [host, port] = base.split(":");
    Bun.connect({
      hostname: host,
      port: Number(port),
      socket: {
        open: (socket) => {
          this.socket = socket;
          socket.write(`GET ${path} HTTP/1.1\r\nHost: ${base}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n`
            + `Sec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\nCF-Connecting-IP: ${address}\r\n\r\n`);
        },
        data: (_socket, data) => this.received(new Uint8Array(data)),
        close: () => this.finish(1006, "connection dropped"),
        error: () => this.finish(1006, "connection error"),
      },
    }).catch(() => this.finish(1006, "couldn't connect"));
  }

  private received(data: Uint8Array) {
    this.buffer = Buffer.concat([this.buffer, data]);
    if (!this.upgraded) {
      const end = Buffer.from(this.buffer).indexOf("\r\n\r\n");
      if (end < 0) return;
      const head = Buffer.from(this.buffer.subarray(0, end)).toString();
      this.buffer = this.buffer.subarray(end + 4);
      if (!head.startsWith("HTTP/1.1 101")) {
        this.finish(1006, head.split("\r\n")[0]);
        return;
      }
      this.upgraded = true;
      for (const frame of this.pending) this.socket?.write(frame);
      this.pending = [];
    }
    for (;;) {
      const frame = this.frame();
      if (!frame) return;
      this.handle(frame.fin, frame.opcode, frame.payload);
    }
  }

  private frame(): { fin: boolean; opcode: number; payload: Uint8Array } | null {
    const b = this.buffer;
    if (b.length < 2) return null;
    let length = b[1] & 0x7f;
    let at = 2;
    if (length === 126) {
      if (b.length < 4) return null;
      length = (b[2] << 8) | b[3];
      at = 4;
    } else if (length === 127) {
      if (b.length < 10) return null;
      length = Number(new DataView(b.buffer, b.byteOffset + 2, 8).getBigUint64(0));
      at = 10;
    }
    if (b.length < at + length) return null;
    const payload = b.slice(at, at + length);
    this.buffer = b.subarray(at + length);
    return { fin: (b[0] & 0x80) !== 0, opcode: b[0] & 0x0f, payload };
  }

  private handle(fin: boolean, opcode: number, payload: Uint8Array) {
    if (opcode === 0x8) {
      const code = payload.length >= 2 ? (payload[0] << 8) | payload[1] : 1005;
      const reason = Buffer.from(payload.subarray(2)).toString();
      this.write(0x8, payload.subarray(0, 2));
      this.finish(code, reason);
      return;
    }
    if (opcode === 0x9) { this.write(0xa, payload); return; }
    if (opcode === 0xa) return;
    if (opcode !== 0x0) this.fragments = { opcode, parts: [] };
    if (!this.fragments) return;
    this.fragments.parts.push(payload);
    if (!fin) return;
    const whole = new Uint8Array(Buffer.concat(this.fragments.parts));
    this.messages.push(this.fragments.opcode === 0x1 ? Buffer.from(whole).toString() : whole);
    this.fragments = null;
    this.wake();
  }

  private write(opcode: number, payload: Uint8Array) {
    const mask = crypto.getRandomValues(new Uint8Array(4));
    const n = payload.length;
    const head = n < 126 ? [0x80 | opcode, 0x80 | n]
      : n < 65536 ? [0x80 | opcode, 0x80 | 126, n >> 8, n & 0xff]
      : [0x80 | opcode, 0x80 | 127, 0, 0, 0, 0, (n >>> 24) & 0xff, (n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff];
    const frame = new Uint8Array(head.length + 4 + n);
    frame.set(head);
    frame.set(mask, head.length);
    for (let index = 0; index < n; index++) frame[head.length + 4 + index] = payload[index] ^ mask[index & 3];
    if (this.upgraded) this.socket?.write(frame); else this.pending.push(frame);
  }

  private finish(code: number, reason: string) {
    if (this.closed) return;
    this.closed = { code, reason };
    this.socket?.end();
    this.wake();
  }

  private async until<T>(take: () => T | undefined, ms = 5000): Promise<T | undefined> {
    const deadline = Date.now() + ms;
    for (;;) {
      const value = take();
      if (value !== undefined) return value;
      const left = deadline - Date.now();
      if (left <= 0) return undefined;
      await new Promise<void>((resolve) => {
        const timer = setTimeout(resolve, left);
        this.wake = () => { clearTimeout(timer); resolve(); };
      });
    }
  }

  async next(ms = 5000): Promise<Message | undefined> {
    return this.until(() => this.messages.shift(), ms);
  }

  async json(ms = 5000): Promise<any> {
    const message = await this.next(ms);
    return typeof message === "string" ? JSON.parse(message) : undefined;
  }

  async closeCode(ms = 5000): Promise<number | undefined> {
    return (await this.until(() => this.closed ?? undefined, ms))?.code;
  }

  send(message: string | Uint8Array) {
    if (typeof message === "string") this.write(0x1, new TextEncoder().encode(message));
    else this.write(0x2, message);
  }

  close(code = 1000) {
    this.write(0x8, new Uint8Array([code >> 8, code & 0xff]));
  }
}

// MARK: Mac keys and the seat proof

type MacKey = { privateKey: KeyObject; raw: Uint8Array; room: string };

function macKey(): MacKey {
  const { privateKey, publicKey } = generateKeyPairSync("x25519");
  const raw = new Uint8Array(publicKey.export({ format: "der", type: "spki" }).subarray(-32));
  return { privateKey, raw, room: roomOf(raw) };
}

function roomOf(raw: Uint8Array): string {
  return createHash("sha256").update("pigeon relay room v1").update(raw).digest().subarray(0, 16).toString("hex");
}

function proof(key: MacKey, room: string, challenge: { key: string; nonce: string }): string {
  const spki = Buffer.concat([Buffer.from("302a300506032b656e032100", "hex"), Buffer.from(challenge.key, "base64")]);
  const shared = diffieHellman({ privateKey: key.privateKey, publicKey: createPublicKey({ key: spki, format: "der", type: "spki" }) });
  return createHmac("sha256", shared)
    .update("pigeon relay seat v1")
    .update(Buffer.from(room, "hex"))
    .update(Buffer.from(challenge.nonce, "base64"))
    .digest("base64");
}

/** A Mac connection that has proven `key` for `room` (default: its own). */
async function seat(key: MacKey, room = key.room, prove = proof): Promise<{ mac: Client; reply: any }> {
  const mac = new Client(`/v1/${room}/mac`);
  const challenge = await mac.json();
  mac.send(JSON.stringify({ t: "prove", key: Buffer.from(key.raw).toString("base64"), proof: prove(key, room, challenge) }));
  return { mac, reply: await mac.json() };
}

function framed(session: number, payload: Uint8Array): Uint8Array {
  const out = new Uint8Array(4 + payload.length);
  new DataView(out.buffer).setUint32(0, session);
  out.set(payload, 4);
  return out;
}

const bytes = (text: string) => new TextEncoder().encode(text);
const same = (a: Message | undefined, b: Uint8Array) =>
  a instanceof Uint8Array && a.length === b.length && a.every((byte, index) => byte === b[index]);

// MARK: Cases

try {
  await waitForRelay();

  {
    const root = await fetch(`http://${base}/`);
    check(root.ok && (await root.text()).includes("Pigeon relay"), "GET / says what it is");
    check((await fetch(`http://${base}/v1/nothex/mac`)).status === 404, "a malformed room is not found");
    check((await fetch(`http://${base}/v1/${"0".repeat(32)}/mac`)).status === 426, "a plain request asks for an upgrade");
  }

  const key = macKey();
  {
    const phone = new Client(`/v1/${key.room}/phone`);
    check((await phone.closeCode()) === 4404, "a phone with no Mac in the room is closed with 4404");
  }

  {
    const stranger = macKey();
    const { mac, reply } = await seat(stranger, key.room);
    check(reply === undefined && (await mac.closeCode()) === 4401, "a Mac key from another room can't take the seat");
  }
  {
    const { mac, reply } = await seat(key, key.room, () => Buffer.alloc(32).toString("base64"));
    check(reply === undefined && (await mac.closeCode()) === 4401, "a wrong proof can't take the seat");
  }
  {
    const mac = new Client(`/v1/${key.room}/mac`);
    const challenge = await mac.json();
    check(challenge?.t === "challenge" && Buffer.from(challenge.key, "base64").length === 32
      && Buffer.from(challenge.nonce, "base64").length === 32, "the Mac is challenged with a key and a nonce");
    mac.send(JSON.stringify({ t: "hello" }));
    check((await mac.closeCode()) === 4400, "anything but a proof is refused");
  }
  {
    // A proof made for one challenge doesn't answer another.
    const first = new Client(`/v1/${key.room}/mac`);
    const second = new Client(`/v1/${key.room}/mac`);
    const [one, two] = [await first.json(), await second.json()];
    second.send(JSON.stringify({ t: "prove", key: Buffer.from(key.raw).toString("base64"), proof: proof(key, key.room, one) }));
    check((await second.closeCode()) === 4401, "a proof replayed against another challenge is refused");
    first.close();
    void two;
  }

  const { mac, reply } = await seat(key);
  check(reply?.t === "seated", "the room's Mac is seated after proving its key");

  {
    const phone = new Client(`/v1/${key.room}/phone`);
    const open = await mac.json();
    const ready = await phone.json();
    check(open?.t === "open" && typeof open.s === "number" && open.s > 0, "the Mac hears about the phone");
    check(ready?.t === "ready", "the phone is told it's through");
    const session = open.s as number;

    phone.send(bytes("hello mac"));
    check(same(await mac.next(), framed(session, bytes("hello mac"))), "a phone record reaches the Mac with its session number");
    mac.send(framed(session, bytes("hello phone")));
    check(same(await phone.next(), bytes("hello phone")), "a Mac record reaches its phone without the session number");

    const other = new Client(`/v1/${key.room}/phone`);
    const otherOpen = await mac.json();
    await other.json();
    check(otherOpen?.s !== session, "each phone gets its own session");
    mac.send(framed(otherOpen.s, bytes("only you")));
    check(same(await other.next(), bytes("only you")) && (await phone.next(300)) === undefined, "records go only to their session");

    const big = new Uint8Array(65535).fill(7);
    phone.send(big);
    check(same(await mac.next(), framed(session, big)), "a full-size Noise record passes");

    mac.send(JSON.stringify({ t: "close", s: otherOpen.s }));
    check((await other.closeCode()) === 1000, "the Mac can close a session");
    check((await mac.next(300)) === undefined, "and isn't told about its own close");

    phone.close(1000);
    const closed = await mac.json();
    check(closed?.t === "close" && closed.s === session, "the Mac hears when a phone leaves");

    mac.send(framed(12345, bytes("nobody")));
    const unknown = await mac.json();
    check(unknown?.t === "close" && unknown.s === 12345, "a record for an unknown session is answered with its close");
  }

  {
    const phone = new Client(`/v1/${key.room}/phone`);
    await mac.json();
    await phone.json();
    phone.send(new Uint8Array(65536));
    check((await phone.closeCode()) === 1009, "a record larger than Noise allows closes the phone");
    await mac.json(); // its close

    const texting = new Client(`/v1/${key.room}/phone`);
    await mac.json();
    await texting.json();
    texting.send("not a record");
    check((await texting.closeCode()) === 4400, "a phone sending text is closed");
    await mac.json();
  }

  {
    const phones: Client[] = [];
    for (let index = 0; index < 8; index++) {
      const phone = new Client(`/v1/${key.room}/phone`);
      await phone.json();
      await mac.json();
      phones.push(phone);
    }
    const ninth = new Client(`/v1/${key.room}/phone`);
    check((await ninth.closeCode()) === 4429, "a ninth phone is turned away");
    for (const phone of phones) phone.close(1000);
    for (let index = 0; index < 8; index++) await mac.json();
  }

  {
    // One address opening phone after phone.
    let refused = 0;
    for (let index = 0; index < 13; index++) {
      const phone = new Client(`/v1/${key.room}/phone`, "203.0.113.7");
      if ((await phone.json())?.t === "ready") {
        await mac.json();
        phone.close(1000);
        await mac.json();
      } else if ((await phone.closeCode()) === 4429) {
        refused++;
      }
    }
    check(refused === 1, `one address gets twelve phone connections a minute (${refused} refused of 13)`);
    const sameNetwork = new Client(`/v1/${key.room}/phone`, "2001:db8:1:2::1");
    for (let index = 0; index < 11; index++) {
      const phone = new Client(`/v1/${key.room}/phone`, `2001:db8:1:2:${index}::${index + 2}`);
      if ((await phone.json())?.t === "ready") { await mac.json(); phone.close(1000); await mac.json(); }
    }
    if ((await sameNetwork.json())?.t === "ready") { await mac.json(); sameNetwork.close(1000); await mac.json(); }
    const thirteenth = new Client(`/v1/${key.room}/phone`, "2001:0db8:0001:0002:ffff::9");
    check((await thirteenth.closeCode()) === 4429, "IPv6 addresses count by their /64");
    const elsewhere = new Client(`/v1/${key.room}/phone`);
    check((await elsewhere.json())?.t === "ready", "while others still get through");
    await mac.json();
    elsewhere.close(1000);
    await mac.json();
  }

  {
    // The Mac reconnects (its old connection silently dropped, say).
    const phone = new Client(`/v1/${key.room}/phone`);
    await phone.json();
    await mac.json();
    const again = await seat(key);
    check(again.reply?.t === "seated", "a reconnecting Mac takes the seat");
    check((await mac.closeCode()) === 4409, "the old Mac connection is closed");
    check((await phone.closeCode()) === 4410, "and so are its phones' sessions");

    const fresh = new Client(`/v1/${key.room}/phone`);
    const open = await again.mac.json();
    check((await fresh.json())?.t === "ready" && open?.t === "open", "a phone reaches the new Mac");
    await Bun.sleep(500);
    check(fresh.closed === null, "the old connection's close doesn't end the new Mac's sessions");
    fresh.send(bytes("still here"));
    check(same(await again.mac.next(), framed(open.s, bytes("still here"))), "and traffic flows");

    again.mac.close(1000);
    check((await fresh.closeCode()) === 4410, "phones are closed when the Mac leaves");
    const late = new Client(`/v1/${key.room}/phone`);
    check((await late.closeCode()) === 4404, "and the room is empty again");
  }

  {
    const pending: Client[] = [];
    for (let index = 0; index < 4; index++) {
      const waiting = new Client(`/v1/${key.room}/mac`);
      await waiting.json();
      pending.push(waiting);
    }
    const fifth = new Client(`/v1/${key.room}/mac`);
    check((await fifth.json())?.t === "challenge", "a fifth connection waiting to prove still gets a challenge");
    check((await pending[0].closeCode()) === 4429, "and the oldest one gives way");
    const codes = await Promise.all([...pending.slice(1), fifth].map((waiting) => waiting.closeCode(15_000)));
    check(codes.every((code) => code === 4408), `connections that never prove are closed after the deadline (${codes})`);
  }
} catch (error) {
  failures++;
  console.log(`FAIL ${error}\n${relayLog}`);
} finally {
  relay.kill();
  await relay.exited;
  rmSync(state, { recursive: true, force: true });
}

console.log(failures === 0 ? "\nall relay checks passed" : `\n${failures} relay check(s) failed`);
process.exit(failures === 0 ? 0 : 1);
