import Foundation

/// What the phone and the Mac say to each other once the Noise channel is
/// up. Version 1.
///
/// Two kinds of message:
/// - `Control`: small JSON objects with a `t` discriminator (lists, input,
///   acknowledgements). JSON so a mismatch is readable in a log and
///   unknown fields are ignored.
/// - `StreamFrame`: one terminal's frames, binary, numbered per stream so
///   the phone can acknowledge them (flow control) and a reconnecting phone
///   can resume where it stopped instead of downloading the scrollback
///   again.
public enum Link {
    public static let version = 1

    /// Bound into every handshake (Noise prologue): a phone and Mac that
    /// disagree on the protocol fail the handshake instead of
    /// misunderstanding each other.
    public static func prologue(mode: ConnectMode) -> Data {
        Data("pigeon-link/\(version)/\(mode.rawValue)".utf8)
    }

    /// First byte on a fresh connection, before the handshake: which
    /// handshake follows.
    public enum ConnectMode: UInt8, Sendable {
        /// A paired phone (Noise IK).
        case connect = 1
        /// Pairing with a one-time secret (Noise IKpsk2).
        case pair = 2
    }

    // MARK: - Handshake payloads

    /// The phone's handshake payload.
    public struct Hello: Codable, Equatable, Sendable {
        public var version: Int
        /// "Pigeon 1.2 (iOS)".
        public var app: String
        /// The phone's name, shown in the Mac's device list.
        public var device: String
        /// Ghostty tag and snapshot format the phone's VT core reads.
        public var ghostty: String
        public var snapshotFormat: Int
        /// Streams to resume: still attached when the last connection
        /// dropped, with the last frame applied.
        public var resume: [Resume]

        public struct Resume: Codable, Equatable, Sendable {
            public var stream: UInt32
            public var tab: String
            public var lastSeq: UInt64
            public init(stream: UInt32, tab: String, lastSeq: UInt64) {
                self.stream = stream; self.tab = tab; self.lastSeq = lastSeq
            }
        }

        public init(version: Int = Link.version, app: String, device: String,
                    ghostty: String, snapshotFormat: Int, resume: [Resume] = []) {
            self.version = version; self.app = app; self.device = device
            self.ghostty = ghostty; self.snapshotFormat = snapshotFormat; self.resume = resume
        }
    }

    /// The Mac's handshake payload. `refusal` set means the Mac accepted
    /// the handshake but won't serve this phone (wrong version, Ghostty
    /// mismatch); the phone shows it and disconnects.
    public struct Welcome: Codable, Equatable, Sendable {
        public var version: Int
        public var mac: String
        public var ghostty: String
        public var snapshotFormat: Int
        public var refusal: String?
        /// Streams from `Hello.resume` the Mac still has: they continue
        /// after `lastSeq`. The rest start over with a snapshot.
        public var resumed: [UInt32]
        /// The relay this Mac is reachable through (nil: none), so phones
        /// paired before it was set, or before it moved, learn it.
        public var relay: URL?

        public init(version: Int = Link.version, mac: String, ghostty: String,
                    snapshotFormat: Int, refusal: String? = nil, resumed: [UInt32] = [], relay: URL? = nil) {
            self.version = version; self.mac = mac; self.ghostty = ghostty
            self.snapshotFormat = snapshotFormat; self.refusal = refusal; self.resumed = resumed
            self.relay = relay
        }
    }

    // MARK: - Control

    public struct TabInfo: Codable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var pwd: String?
        public var window: Int
        public var group: String?
        public var selected: Bool
        /// A coding agent in it is working (hooks).
        public var busy: Bool
        public var unread: Bool
        /// "claude-code" / "codex" / "pi" when one reported in.
        public var agent: String?
        /// Waiting for an approval or an answer.
        public var waiting: Bool

        public init(id: String, title: String, pwd: String? = nil, window: Int = 0,
                    group: String? = nil, selected: Bool = false, busy: Bool = false,
                    unread: Bool = false, agent: String? = nil, waiting: Bool = false) {
            self.id = id; self.title = title; self.pwd = pwd; self.window = window
            self.group = group; self.selected = selected; self.busy = busy
            self.unread = unread; self.agent = agent; self.waiting = waiting
        }
    }

    /// A key press from the phone, by name, so the Mac encodes it the way
    /// its terminal's current modes require (Kitty keyboard protocol,
    /// application cursor keys…).
    public struct Key: Codable, Equatable, Sendable {
        /// "a"…"z", "0"…"9", punctuation ("-", "/", …), or a named key:
        /// enter, tab, escape, backspace, delete, space, up, down, left,
        /// right, home, end, pageup, pagedown, insert, f1…f12.
        public var key: String
        public var mods: Mods

        public struct Mods: OptionSet, Codable, Equatable, Hashable, Sendable {
            public let rawValue: UInt8
            public init(rawValue: UInt8) { self.rawValue = rawValue }
            public static let shift = Mods(rawValue: 1)
            public static let ctrl = Mods(rawValue: 2)
            public static let alt = Mods(rawValue: 4)
            public static let cmd = Mods(rawValue: 8)
        }

        public init(_ key: String, mods: Mods = []) { self.key = key; self.mods = mods }
    }

    public enum Control: Equatable, Sendable {
        // Phone → Mac
        /// The phone's first message on every connection: it is listening,
        /// send the tab list. On a pairing connection this is also the
        /// proof the phone knows the code's secret (see
        /// `SecureChannel.accept`), so the Mac sends nothing before it.
        case ready
        /// Start mirroring a tab as `stream` (chosen by the phone).
        case attach(stream: UInt32, tab: String)
        case detach(stream: UInt32)
        /// Frames up to `seq` are applied; also returns flow-control credit.
        case ack(stream: UInt32, seq: UInt64)
        /// The phone lost its state for this stream: send a new snapshot.
        case resync(stream: UInt32)
        /// Typed text (keyboard, dictation, an input method's commit).
        case text(tab: String, text: String)
        /// Pasted text: goes through bracketed paste.
        case paste(tab: String, text: String)
        case key(tab: String, key: Key)
        /// Make this tab the selected one on the Mac.
        case select(tab: String)
        /// Follow a tab's coding-agent session (`Agent.Update`s), until
        /// `unwatch` or the connection ends.
        case watch(tab: String)
        case unwatch(tab: String)
        /// Act on an agent session; answered by `acted` with the same id.
        case act(id: UInt32, action: Agent.Action)

        // Mac → phone
        case tabs([TabInfo])
        /// The Mac stopped this stream (tab closed, refused).
        case detached(stream: UInt32, reason: String)
        case error(String)
        /// A watched tab's agent session: all of it first, then changes.
        case agent(Agent.Update)
        /// An `act` was done (`error` nil), or why it wasn't.
        case acted(id: UInt32, error: String?)
    }

    // MARK: - Stream frames

    public enum TerminalFrame: Equatable, Sendable {
        /// Ghostty snapshot format: replace the replica.
        case snapshot(Data)
        case output(Data)
        case resize(cols: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32)
        case closed
    }

    public struct StreamFrame: Equatable, Sendable {
        public var stream: UInt32
        /// 1, 2, 3… per stream, never reused while the stream lives (a
        /// resync continues the count).
        public var seq: UInt64
        public var frame: TerminalFrame
        public init(stream: UInt32, seq: UInt64, frame: TerminalFrame) {
            self.stream = stream; self.seq = seq; self.frame = frame
        }
    }

    public enum Message: Equatable, Sendable {
        case control(Control)
        case frame(StreamFrame)
    }
}

// MARK: - Control JSON

extension Link.Control: Codable {
    private enum Keys: String, CodingKey {
        case t, stream, tab, seq, text, key, tabs, reason, message, id, action, update, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .t) {
        case "ready": self = .ready
        case "attach": self = .attach(stream: try c.decode(UInt32.self, forKey: .stream), tab: try c.decode(String.self, forKey: .tab))
        case "detach": self = .detach(stream: try c.decode(UInt32.self, forKey: .stream))
        case "ack": self = .ack(stream: try c.decode(UInt32.self, forKey: .stream), seq: try c.decode(UInt64.self, forKey: .seq))
        case "resync": self = .resync(stream: try c.decode(UInt32.self, forKey: .stream))
        case "text": self = .text(tab: try c.decode(String.self, forKey: .tab), text: try c.decode(String.self, forKey: .text))
        case "paste": self = .paste(tab: try c.decode(String.self, forKey: .tab), text: try c.decode(String.self, forKey: .text))
        case "key": self = .key(tab: try c.decode(String.self, forKey: .tab), key: try c.decode(Link.Key.self, forKey: .key))
        case "select": self = .select(tab: try c.decode(String.self, forKey: .tab))
        case "tabs": self = .tabs(try c.decode([Link.TabInfo].self, forKey: .tabs))
        case "detached": self = .detached(stream: try c.decode(UInt32.self, forKey: .stream), reason: try c.decode(String.self, forKey: .reason))
        case "error": self = .error(try c.decode(String.self, forKey: .message))
        case "watch": self = .watch(tab: try c.decode(String.self, forKey: .tab))
        case "unwatch": self = .unwatch(tab: try c.decode(String.self, forKey: .tab))
        case "act": self = .act(id: try c.decode(UInt32.self, forKey: .id), action: try c.decode(Link.Agent.Action.self, forKey: .action))
        case "agent": self = .agent(try c.decode(Link.Agent.Update.self, forKey: .update))
        case "acted": self = .acted(id: try c.decode(UInt32.self, forKey: .id), error: try c.decodeIfPresent(String.self, forKey: .error))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .t, in: c, debugDescription: "unknown control \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .ready:
            try c.encode("ready", forKey: .t)
        case .attach(let stream, let tab):
            try c.encode("attach", forKey: .t); try c.encode(stream, forKey: .stream); try c.encode(tab, forKey: .tab)
        case .detach(let stream):
            try c.encode("detach", forKey: .t); try c.encode(stream, forKey: .stream)
        case .ack(let stream, let seq):
            try c.encode("ack", forKey: .t); try c.encode(stream, forKey: .stream); try c.encode(seq, forKey: .seq)
        case .resync(let stream):
            try c.encode("resync", forKey: .t); try c.encode(stream, forKey: .stream)
        case .text(let tab, let text):
            try c.encode("text", forKey: .t); try c.encode(tab, forKey: .tab); try c.encode(text, forKey: .text)
        case .paste(let tab, let text):
            try c.encode("paste", forKey: .t); try c.encode(tab, forKey: .tab); try c.encode(text, forKey: .text)
        case .key(let tab, let key):
            try c.encode("key", forKey: .t); try c.encode(tab, forKey: .tab); try c.encode(key, forKey: .key)
        case .select(let tab):
            try c.encode("select", forKey: .t); try c.encode(tab, forKey: .tab)
        case .tabs(let tabs):
            try c.encode("tabs", forKey: .t); try c.encode(tabs, forKey: .tabs)
        case .detached(let stream, let reason):
            try c.encode("detached", forKey: .t); try c.encode(stream, forKey: .stream); try c.encode(reason, forKey: .reason)
        case .error(let message):
            try c.encode("error", forKey: .t); try c.encode(message, forKey: .message)
        case .watch(let tab):
            try c.encode("watch", forKey: .t); try c.encode(tab, forKey: .tab)
        case .unwatch(let tab):
            try c.encode("unwatch", forKey: .t); try c.encode(tab, forKey: .tab)
        case .act(let id, let action):
            try c.encode("act", forKey: .t); try c.encode(id, forKey: .id); try c.encode(action, forKey: .action)
        case .agent(let update):
            try c.encode("agent", forKey: .t); try c.encode(update, forKey: .update)
        case .acted(let id, let error):
            try c.encode("acted", forKey: .t); try c.encode(id, forKey: .id); try c.encodeIfPresent(error, forKey: .error)
        }
    }
}
