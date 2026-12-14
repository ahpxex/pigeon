// The Pigeon relay: a paired iPhone reaches its Mac through here when the
// two aren't on the same network.
//
// Everything that crosses it is the Noise channel the phone and the Mac
// already run (the same as on the LAN): the relay sees ciphertext only and
// can neither read nor forge it. What it has to get right is who sits
// where:
//
//   /v1/<room>/mac    The Mac's seat. The room is derived from the Mac's
//                     X25519 public key (see roomOf), and the seat is
//                     taken only by proving the matching private key: the
//                     relay sends an ephemeral public key and a nonce, the
//                     Mac answers with an HMAC keyed by their DH. Someone
//                     who knows the room can't sit in it and lock the Mac
//                     out. The newest proven connection replaces the old.
//   /v1/<room>/phone  A phone. Only while the Mac is seated (otherwise
//                     closed with 4404); each phone gets a session number,
//                     the Mac hears {"t":"open","s":n}, then the phone
//                     hears {"t":"ready"}.
//
// Frames: on a phone's socket every binary message is one Noise record.
// On the Mac's socket a binary message is a 4-byte session number (big
// endian) followed by the record; text messages are {"t":"open","s":n}
// (relay → Mac) and {"t":"close","s":n} (either way).
//
// What it defends against, and what it doesn't. Records are Noise
// ciphertext end to end, so the relay (or whoever runs it, or anyone on
// the path) can't read or forge a session; the Mac's seat needs its
// private key. Rooms aren't secret beyond the Mac's public key, which is
// in its pairing codes: someone who has seen one can still knock on the
// room — hold the eight phone slots for a while (the Mac closes each
// session that doesn't complete the Noise handshake within its deadline)
// or keep the queue of connections waiting to prove the Mac busy (the
// real Mac proves within a round trip, so it gets through). Limits are
// per client address with no budget shared across a room, since a shared
// one is a switch anyone who knows the room could flip. The full fix for
// slot-holding would be the Mac telling the relay which sessions passed
// Noise, so the oldest unauthenticated one gives way when full.
//
// One Durable Object per room, on the WebSocket Hibernation API: nothing
// lives in memory between events (sockets carry their role in their
// attachment), so an idle room costs nothing. Clients keep connections
// alive with WebSocket pings, which the runtime answers without waking
// the room.

import { DurableObject } from "cloudflare:workers";

export interface Env {
  ROOMS: DurableObjectNamespace<Room>;
}

const PATH = /^\/v1\/([0-9a-f]{32})\/(mac|phone)$/;
/** Noise.maxMessage: the largest record either side sends. */
const MAX_RECORD = 65535;
const MAX_PHONES = 8;
const MAX_PENDING = 4;
/** Phone connections one address may open per minute. Per address, not
 *  per room: a room-wide budget is one anybody who knows the room can
 *  spend for everyone. */
const OPENS_PER_MINUTE = 12;
/** Addresses the open rate keeps count of: when more have connected
 *  within a minute, the one seen least recently is forgotten. Every
 *  address has a count of its own — a shared one would be a budget one
 *  party could spend for the rest, and so would a room-wide limit (which
 *  saves nothing: a refused connection is billed like an admitted one).
 *  MAX_PHONES caps what is open at once. */
const TRACKED_ADDRESSES = 1024;
const PROOF_DEADLINE_MS = 10_000;

const encoder = new TextEncoder();
const ROOM_LABEL = encoder.encode("pigeon relay room v1");
const SEAT_LABEL = encoder.encode("pigeon relay seat v1");

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const match = PATH.exec(url.pathname);
    if (!match) {
      return url.pathname === "/"
        ? new Response("Pigeon relay\n")
        : new Response("not found\n", { status: 404 });
    }
    // Checked here, before the room: requests the room never sees cost
    // nothing there.
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected a WebSocket upgrade\n", { status: 426 });
    }
    const room = env.ROOMS.get(env.ROOMS.idFromName(match[1]));
    return room.fetch(request);
  },
};

type Seat =
  | { role: "pending"; room: string; key: string; nonce: string; since: number }
  | { role: "mac" }
  | { role: "phone"; session: number }
  /** Closed by the room (replaced, or its Mac went away): its close
   *  arrives later and must not be taken for the departure of whoever
   *  holds that seat now. */
  | { role: "gone" };

export class Room extends DurableObject<Env> {
  /** Recent phone arrivals (ms) by client address, for the open rate.
   *  In memory only: it starts over when the room wakes, which only
   *  happens after a quiet spell anyway. */
  private opens = new Map<string, number[]>();

  async fetch(request: Request): Promise<Response> {
    const [, room, side] = PATH.exec(new URL(request.url).pathname) ?? [];
    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server);
    if (side === "mac") {
      await this.challenge(server, room);
    } else {
      this.admitPhone(server, addressKey(request.headers.get("CF-Connecting-IP")));
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  // MARK: The Mac's seat

  private async challenge(socket: WebSocket, room: string) {
    // Room for one more: the oldest waiting connection gives way rather
    // than the new one, so connections that never prove can't keep the
    // real Mac from getting a challenge (it answers within a round trip).
    const pending = this.sockets("pending");
    if (pending.length >= MAX_PENDING) {
      const oldest = pending.reduce((a, b) => (since(a) <= since(b) ? a : b));
      retire(oldest, 4429, "too many connections waiting to prove the Mac");
    }
    const pair = (await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"])) as CryptoKeyPair;
    const key = new Uint8Array((await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer);
    const publicKey = new Uint8Array((await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer);
    const nonce = crypto.getRandomValues(new Uint8Array(32));
    socket.serializeAttachment({
      role: "pending", room, key: base64(key), nonce: base64(nonce), since: Date.now(),
    } satisfies Seat);
    socket.send(JSON.stringify({ t: "challenge", key: base64(publicKey), nonce: base64(nonce) }));
    if ((await this.ctx.storage.getAlarm()) === null) {
      await this.ctx.storage.setAlarm(Date.now() + PROOF_DEADLINE_MS);
    }
  }

  /** The Mac's answer: its public key and HMAC(DH, label ‖ room ‖ nonce). */
  private async prove(socket: WebSocket, seat: Extract<Seat, { role: "pending" }>, message: string | ArrayBuffer) {
    let macKey: Uint8Array, proof: Uint8Array;
    try {
      if (typeof message !== "string") throw new Error("binary");
      const answer = JSON.parse(message);
      if (answer?.t !== "prove") throw new Error("not a proof");
      macKey = unbase64(answer.key);
      proof = unbase64(answer.proof);
      if (macKey.length !== 32 || proof.length !== 32) throw new Error("sizes");
    } catch {
      socket.close(4400, "expected the Mac's proof");
      return;
    }
    const valid = (await roomOf(macKey)) === seat.room && await verifies(seat, macKey, proof);
    if (!valid) {
      socket.close(4401, "not this room's Mac");
      return;
    }
    // One Mac per room: the newest proof wins (the old connection is
    // usually one the network dropped without telling). Its phones'
    // sessions belonged to it.
    for (const old of this.sockets("mac")) retire(old, 4409, "the Mac connected again");
    for (const phone of this.sockets("phone")) retire(phone, 4410, "the Mac reconnected");
    socket.serializeAttachment({ role: "mac" } satisfies Seat);
    socket.send(JSON.stringify({ t: "seated" }));
  }

  async alarm() {
    // Connections that never proved the Mac within the deadline; then
    // wake again when the next one is due.
    const now = Date.now();
    let next = Infinity;
    for (const socket of this.sockets("pending")) {
      const seat = socket.deserializeAttachment() as Extract<Seat, { role: "pending" }>;
      const due = seat.since + PROOF_DEADLINE_MS;
      if (due <= now) {
        retire(socket, 4408, "no proof in time");
      } else {
        next = Math.min(next, due);
      }
    }
    if (next < Infinity) await this.ctx.storage.setAlarm(next);
  }

  // MARK: Phones

  private admitPhone(socket: WebSocket, address: string) {
    const mac = this.sockets("mac")[0];
    if (!mac) {
      socket.close(4404, "the Mac isn't connected to the relay");
      return;
    }
    // Sessions that never complete the Noise handshake don't hold a slot
    // for long: the Mac closes them after its handshake deadline.
    const now = Date.now();
    for (const [key, times] of this.opens) {
      const recent = times.filter((at) => now - at < 60_000);
      if (recent.length) this.opens.set(key, recent); else this.opens.delete(key);
    }
    const recent = this.opens.get(address) ?? [];
    if (this.sockets("phone").length >= MAX_PHONES || recent.length >= OPENS_PER_MINUTE) {
      socket.close(4429, "too many connections to this Mac");
      return;
    }
    // Most recent last (a Map keeps insertion order), so the first key
    // is the address seen least recently.
    this.opens.delete(address);
    if (this.opens.size >= TRACKED_ADDRESSES) this.opens.delete(this.opens.keys().next().value!);
    this.opens.set(address, [...recent, now]);
    const used = new Set(this.sockets("phone").map((phone) => (phone.deserializeAttachment() as { session: number }).session));
    let session: number;
    do {
      session = crypto.getRandomValues(new Uint32Array(1))[0];
    } while (session === 0 || used.has(session));
    socket.serializeAttachment({ role: "phone", session } satisfies Seat);
    mac.send(JSON.stringify({ t: "open", s: session }));
    socket.send(JSON.stringify({ t: "ready" }));
  }

  // MARK: Traffic

  async webSocketMessage(socket: WebSocket, message: string | ArrayBuffer) {
    const seat = socket.deserializeAttachment() as Seat | null;
    switch (seat?.role) {
      case "pending":
        await this.prove(socket, seat, message);
        return;
      case "phone": {
        if (typeof message === "string") {
          socket.close(4400, "records are binary");
          return;
        }
        if (message.byteLength > MAX_RECORD) {
          socket.close(1009, "record too large");
          return;
        }
        const mac = this.sockets("mac")[0];
        if (!mac) {
          socket.close(4410, "the Mac went away");
          return;
        }
        const framed = new Uint8Array(4 + message.byteLength);
        new DataView(framed.buffer).setUint32(0, seat.session);
        framed.set(new Uint8Array(message), 4);
        mac.send(framed);
        return;
      }
      case "mac": {
        if (typeof message === "string") {
          let note: { t?: string; s?: number };
          try { note = JSON.parse(message); } catch { return; }
          if (note.t === "close" && typeof note.s === "number") {
            const phone = this.phone(note.s);
            if (phone) retire(phone, 1000, "closed by the Mac");
          }
          return;
        }
        if (message.byteLength < 4 || message.byteLength > 4 + MAX_RECORD) return;
        const session = new DataView(message).getUint32(0);
        const phone = this.phone(session);
        if (phone) {
          phone.send(message.slice(4));
        } else {
          socket.send(JSON.stringify({ t: "close", s: session }));
        }
        return;
      }
      case "gone":
        return;
      default:
        socket.close(1011, "unknown connection");
    }
  }

  async webSocketClose(socket: WebSocket, code: number, reason: string) {
    this.departed(socket);
    socket.serializeAttachment({ role: "gone" } satisfies Seat);
    // Completes the closing handshake (1005/1006 can't be sent back).
    try { socket.close(code === 1005 || code === 1006 ? 1000 : code, reason); } catch {}
  }

  async webSocketError(socket: WebSocket) {
    this.departed(socket);
    socket.serializeAttachment({ role: "gone" } satisfies Seat);
  }

  private departed(socket: WebSocket) {
    const seat = socket.deserializeAttachment() as Seat | null;
    if (seat?.role === "phone") {
      this.sockets("mac")[0]?.send(JSON.stringify({ t: "close", s: seat.session }));
    } else if (seat?.role === "mac") {
      for (const phone of this.sockets("phone")) retire(phone, 4410, "the Mac went away");
    }
  }

  // MARK: Helpers

  /** Open sockets in this role. */
  private sockets(role: Seat["role"]): WebSocket[] {
    return this.ctx.getWebSockets().filter((socket) =>
      socket.readyState === WebSocket.OPEN && (socket.deserializeAttachment() as Seat | null)?.role === role);
  }

  private phone(session: number): WebSocket | undefined {
    return this.sockets("phone").find((socket) => (socket.deserializeAttachment() as { session: number }).session === session);
  }
}

/** Whom the open rate counts: the client address, or for IPv6 its /64
 *  (one subscriber's network: an address per request costs nothing). */
function addressKey(address: string | null): string {
  if (!address) return "unknown";
  if (!address.includes(":")) return address;
  const [head, tail = ""] = address.split("::");
  const left = head ? head.split(":") : [];
  const right = tail ? tail.split(":") : [];
  const groups = address.includes("::")
    ? [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right]
    : left;
  return groups.slice(0, 4).map((group) => group.toLowerCase().replace(/^0+(?=.)/, "")).join(":") + "::/64";
}

function since(socket: WebSocket): number {
  return (socket.deserializeAttachment() as { since?: number } | null)?.since ?? 0;
}

function retire(socket: WebSocket, code: number, reason: string) {
  socket.serializeAttachment({ role: "gone" } satisfies Seat);
  try { socket.close(code, reason); } catch {}
}

/** The room a Mac's key sits in: the first 16 bytes of
 *  SHA-256("pigeon relay room v1" ‖ key), hex. Not PairingCode.macID —
 *  that one is in every Bonjour advertisement on the Mac's networks. */
export async function roomOf(macKey: Uint8Array): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", concat(ROOM_LABEL, macKey)));
  return [...digest.subarray(0, 16)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function verifies(seat: Extract<Seat, { role: "pending" }>, macKey: Uint8Array, proof: Uint8Array) {
  try {
    const ours = await crypto.subtle.importKey("pkcs8", unbase64(seat.key), { name: "X25519" }, false, ["deriveBits"]);
    const theirs = await crypto.subtle.importKey("raw", macKey, { name: "X25519" }, false, []);
    const shared = await crypto.subtle.deriveBits({ name: "X25519", public: theirs } as SubtleCryptoDeriveKeyAlgorithm, ours, 256);
    const hmac = await crypto.subtle.importKey("raw", shared, { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
    const room = hexBytes(seat.room);
    // Constant-time comparison inside verify.
    return await crypto.subtle.verify("HMAC", hmac, proof, concat(SEAT_LABEL, room, unbase64(seat.nonce)));
  } catch {
    // A low-order point (all-zero shared secret) and the like.
    return false;
  }
}

function concat(...parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) { out.set(part, at); at += part.length; }
  return out;
}

function hexBytes(hex: string): Uint8Array {
  return new Uint8Array(hex.match(/../g)!.map((pair) => parseInt(pair, 16)));
}

function base64(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes));
}

function unbase64(text: unknown): Uint8Array {
  if (typeof text !== "string") throw new Error("not base64");
  return Uint8Array.from(atob(text), (char) => char.charCodeAt(0));
}
