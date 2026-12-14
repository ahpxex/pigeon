import CryptoKit
import Foundation
import Network
import PigeonLink
import PigeonReplica

/// The phone's side of the link to one paired Mac: the encrypted
/// connection, the Mac's tab list, and the terminals it mirrors (streams),
/// each a replica fed snapshot-then-frames and acknowledged as applied.
///
/// One instance per Mac for the life of the pairing, across connections:
/// when a connection drops, `connect(resume: true)` asks the Mac to
/// continue every stream from the last frame applied (`Hello.resume`).
/// Streams the Mac no longer has (its grace period ran out, or it
/// restarted) are attached again under the same id when
/// `reattachLostStreams` is set, starting over from a snapshot.
///
/// The iPhone app and the stand-in phone the Mac's tests use
/// (link-check) both run this, so the tests exercise the phone's code.
///
/// Threads: everything is under one lock, which is never held while
/// awaiting. Frames are applied by the receive task; a renderer reads a
/// stream's replica (or its `screen`) through `withStream`. `onEvent` is
/// called outside the lock, from any thread.
public final class MacConnection: @unchecked Sendable {
    public enum Event: Sendable {
        /// A connection is up (after `ready`).
        case connected
        case tabs([Link.TabInfo])
        /// A stream applied frames: redraw it.
        case frames(stream: UInt32)
        /// The Mac stopped a stream (tab closed, refused).
        case detached(stream: UInt32, reason: String)
        /// The Mac reported an error (a refused paste, an unknown tab).
        case error(String)
        /// A watched tab's agent session changed (`agentView(tab:)`).
        case agent(tab: String)
        /// The connection ended; nil reason when `disconnect()` asked.
        case disconnected(reason: String?)
    }

    public final class Stream {
        public let id: UInt32
        public let tab: String
        public internal(set) var replica: ReplicaTerminal?
        /// The viewport as plain values for drawing; update it from
        /// `replica` inside `withStream`.
        public let screen = ReplicaScreen()
        public internal(set) var lastSeq: UInt64 = 0
        var ackedSeq: UInt64 = 0
        public internal(set) var frames = 0, snapshots = 0, bytes = 0
        public internal(set) var closed = false
        public internal(set) var detached: String?
        public internal(set) var lastFrameAt = Date()
        /// Bytes applied since the last acknowledgement (snapshots
        /// excluded), and the most that ever were.
        public internal(set) var unacked = 0
        public internal(set) var maxUnacked = 0
        /// The stream went wrong on this side (a gap in its frames, a
        /// snapshot the core couldn't read); a resync starts it over.
        public internal(set) var failure: String?

        init(id: UInt32, tab: String) { self.id = id; self.tab = tab }
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    /// How a connection reaches the Mac.
    public enum Route: String, Sendable {
        /// Straight to the Mac (the same network, or a VPN).
        case direct
        /// Through the relay (`RelayTransport`).
        case relay
    }

    public let phoneKey: Curve25519.KeyAgreement.PrivateKey
    public let macKey: Curve25519.KeyAgreement.PublicKey

    private let lock = NSLock()
    private var hello: Link.Hello
    private var channel: SecureChannel?
    private var generation = 0
    private var _tabs: [Link.TabInfo] = []
    private var streams: [UInt32: Stream] = [:]
    private var nextStreamID: UInt32 = 1
    private var _ackInterval: TimeInterval = 0.05
    private var _onEvent: (@Sendable (Event) -> Void)?
    private var _reattachLostStreams = true
    /// Tabs whose agent session this phone watches: watched again on
    /// every connection (the Mac answers with the whole session).
    private var watched: Set<String> = []
    private var agentViews: [String: Link.Agent.View] = [:]
    /// Agent actions waiting for the Mac's answer, by action id.
    private var actions: [UInt32: CheckedContinuation<String?, Error>] = [:]
    private var nextActionID: UInt32 = 1
    private var _route: Route?

    public init(phoneKey: Curve25519.KeyAgreement.PrivateKey, macKey: Curve25519.KeyAgreement.PublicKey,
                hello: Link.Hello) {
        self.phoneKey = phoneKey
        self.macKey = macKey
        self.hello = hello
    }

    public var onEvent: (@Sendable (Event) -> Void)? {
        get { locked { _onEvent } }
        set { locked { _onEvent = newValue } }
    }

    /// How often applied frames are acknowledged. The Mac keeps at most a
    /// window of unacknowledged bytes in flight per stream, so a phone
    /// that acknowledges slowly receives slowly (tests use this).
    public var ackInterval: TimeInterval {
        get { locked { _ackInterval } }
        set { locked { _ackInterval = max(0.01, newValue) } }
    }

    public var reattachLostStreams: Bool {
        get { locked { _reattachLostStreams } }
        set { locked { _reattachLostStreams = newValue } }
    }

    public var tabs: [Link.TabInfo] { locked { _tabs } }
    public var isConnected: Bool { locked { channel != nil } }
    /// How the current connection reaches the Mac (nil: not connected).
    public var route: Route? { locked { channel == nil ? nil : _route } }
    public var streamIDs: [UInt32] { locked { Array(streams.keys).sorted() } }

    /// Read (or update the screen of) one stream under the lock. Keep it
    /// short: frames wait meanwhile.
    public func withStream<T>(_ id: UInt32, _ body: (Stream) throws -> T) rethrows -> T? {
        try locked { try streams[id].map(body) }
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Connecting

    /// Open a connection (closing any current one) and start receiving.
    /// `pairingSecret` set = pair with the code's secret. `resume` asks the
    /// Mac to continue the streams already here.
    @discardableResult
    public func connect(to endpoint: NWEndpoint, pairingSecret: Data? = nil, resume: Bool,
                        timeout: TimeInterval = 5) async throws -> Link.Welcome {
        let transport = try await FramedTCPTransport.connect(to: endpoint, timeout: timeout)
        return try await connect(over: transport, route: .direct, pairingSecret: pairingSecret, resume: resume,
                                 timeout: timeout)
    }

    /// The same over a transport that is already open (closed if the
    /// handshake fails).
    @discardableResult
    public func connect(over transport: LinkTransport, route: Route, pairingSecret: Data? = nil, resume: Bool,
                        timeout: TimeInterval = 5) async throws -> Link.Welcome {
        var hello = locked { self.hello }
        if resume {
            hello.resume = locked {
                streams.values.filter { !$0.closed && $0.detached == nil }
                    .map { Link.Hello.Resume(stream: $0.id, tab: $0.tab, lastSeq: $0.lastSeq) }
            }
        }
        let (channel, welcome) = try await Self.handshake(
            over: transport, macKey: macKey, phoneKey: phoneKey, pairingSecret: pairingSecret, hello: hello,
            timeout: timeout)
        let (generation, lost, orphaned): (Int, [Stream], [CheckedContinuation<String?, Error>]) = locked {
            self.channel?.close()
            self.channel = channel
            self._route = route
            self.generation += 1
            // Actions sent on the connection this one replaces get no
            // answer.
            let orphaned = Array(actions.values)
            actions.removeAll()
            // Streams the Mac didn't resume are gone on its side.
            let lost = streams.values.filter { !welcome.resumed.contains($0.id) }
            for stream in lost { streams.removeValue(forKey: stream.id) }
            return (self.generation, _reattachLostStreams ? lost.filter { !$0.closed && $0.detached == nil } : [],
                    orphaned)
        }
        for continuation in orphaned {
            continuation.resume(throwing: Failure("the connection to the Mac dropped before it answered"))
        }
        try await channel.send(.control(.ready))
        for tab in locked({ watched.sorted() }) {
            try await channel.send(.control(.watch(tab: tab)))
        }
        Task { await self.receive(on: channel, generation: generation) }
        Task { await self.acknowledge(on: channel, generation: generation) }
        emit(.connected)
        for stream in lost {
            try? await attach(tab: stream.tab, as: stream.id)
        }
        return welcome
    }

    /// A handshake with a throwaway identity, closed right away: what a
    /// stranger or a phone with a wrong secret gets (tests).
    public static func probe(_ endpoint: NWEndpoint, macKey: Curve25519.KeyAgreement.PublicKey,
                             phoneKey: Curve25519.KeyAgreement.PrivateKey, pairingSecret: Data?,
                             hello: Link.Hello, timeout: TimeInterval = 5) async throws -> Link.Welcome {
        let transport = try await FramedTCPTransport.connect(to: endpoint, timeout: timeout)
        return try await probe(over: transport, macKey: macKey, phoneKey: phoneKey, pairingSecret: pairingSecret,
                               hello: hello, timeout: timeout)
    }

    public static func probe(over transport: LinkTransport, macKey: Curve25519.KeyAgreement.PublicKey,
                             phoneKey: Curve25519.KeyAgreement.PrivateKey, pairingSecret: Data?,
                             hello: Link.Hello, timeout: TimeInterval = 5) async throws -> Link.Welcome {
        let (channel, welcome) = try await handshake(
            over: transport, macKey: macKey, phoneKey: phoneKey, pairingSecret: pairingSecret, hello: hello,
            timeout: timeout)
        channel.close()
        return welcome
    }

    /// The Noise handshake, given up after `timeout`: whatever answered on
    /// this endpoint (possibly not the Mac: Bonjour names can be claimed by
    /// anyone) must not keep the phone waiting.
    static func handshake(over transport: LinkTransport, macKey: Curve25519.KeyAgreement.PublicKey,
                          phoneKey: Curve25519.KeyAgreement.PrivateKey, pairingSecret: Data?,
                          hello: Link.Hello, timeout: TimeInterval) async throws -> (SecureChannel, Link.Welcome) {
        try await withThrowingTaskGroup(of: (SecureChannel, Link.Welcome)?.self) { group in
            group.addTask {
                try await SecureChannel.connect(
                    over: transport, macKey: macKey, phoneKey: phoneKey, pairingSecret: pairingSecret, hello: hello)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let result { return result }
                // Timed out: closing the transport ends the handshake's wait.
                transport.close()
                throw Failure("no answer from the Mac")
            }
            throw Failure("no answer from the Mac")
        }
    }

    /// Close the connection. Streams stay, to resume on the next connect.
    public func disconnect() {
        let closed: Bool = locked {
            guard let channel else { return false }
            channel.close()
            self.channel = nil
            generation += 1
            return true
        }
        failActions()
        if closed { emit(.disconnected(reason: nil)) }
    }

    // MARK: Agent sessions

    /// Follow a tab's agent session (`agentView(tab:)`, `.agent` events),
    /// now and on every later connection.
    public func watch(tab: String) async throws {
        locked { _ = watched.insert(tab) }
        try await send(.watch(tab: tab))
    }

    public func unwatch(tab: String) async throws {
        locked {
            watched.remove(tab)
            agentViews.removeValue(forKey: tab)
        }
        try await send(.unwatch(tab: tab))
    }

    public var watchedTabs: Set<String> { locked { watched } }

    public func agentView(tab: String) -> Link.Agent.View? { locked { agentViews[tab] } }

    /// Ask the Mac to act on an agent session. Returns nil when done, or
    /// the Mac's reason for refusing; throws when the connection is down
    /// or drops before the answer (the action may or may not have
    /// happened).
    public func perform(_ action: Link.Agent.Action) async throws -> String? {
        guard let channel = locked({ channel }) else { throw Failure("not connected") }
        let id: UInt32 = locked {
            while actions[nextActionID] != nil || nextActionID == 0 { nextActionID &+= 1 }
            defer { nextActionID &+= 1 }
            return nextActionID
        }
        return try await withCheckedThrowingContinuation { continuation in
            locked { actions[id] = continuation }
            Task {
                do {
                    try await channel.send(.control(.act(id: id, action: action)))
                } catch {
                    locked { actions.removeValue(forKey: id) }?.resume(throwing: error)
                }
            }
        }
    }

    private func failActions() {
        let pending = locked {
            defer { actions.removeAll() }
            return Array(actions.values)
        }
        for continuation in pending {
            continuation.resume(throwing: Failure("the connection to the Mac dropped before it answered"))
        }
    }

    // MARK: Streams

    /// Mirror a tab. Returns the stream id; frames start with a snapshot.
    @discardableResult
    public func attach(tab: String) async throws -> UInt32 {
        let id: UInt32 = locked {
            while streams[nextStreamID] != nil || nextStreamID == 0 { nextStreamID &+= 1 }
            defer { nextStreamID &+= 1 }
            return nextStreamID
        }
        try await attach(tab: tab, as: id)
        return id
    }

    /// Mirror a tab under a chosen stream id (tests; reattaching).
    public func attach(tab: String, as id: UInt32) async throws {
        locked { streams[id] = Stream(id: id, tab: tab) }
        try await send(.attach(stream: id, tab: tab))
    }

    public func detach(stream id: UInt32) async throws {
        locked { _ = streams.removeValue(forKey: id) }
        try await send(.detach(stream: id))
    }

    /// Ask for a fresh snapshot of a stream (after a local failure).
    public func resync(stream id: UInt32) async throws {
        locked { streams[id]?.failure = nil }
        try await send(.resync(stream: id))
    }

    public func send(_ control: Link.Control) async throws {
        guard let channel = locked({ channel }) else { throw Failure("not connected") }
        try await channel.send(.control(control))
    }

    // MARK: Receiving

    private func receive(on channel: SecureChannel, generation: Int) async {
        while true {
            let message: Link.Message
            do {
                message = try await channel.receive()
            } catch {
                let current: Bool = locked {
                    guard generation == self.generation else { return false }
                    self.channel = nil
                    self.generation += 1
                    return true
                }
                if current {
                    failActions()
                    emit(.disconnected(reason: Self.describe(error)))
                }
                return
            }
            let event: Event? = locked {
                guard generation == self.generation else { return nil }
                switch message {
                case .control(.tabs(let list)):
                    _tabs = list
                    return .tabs(list)
                case .control(.error(let text)):
                    return .error(text)
                case .control(.detached(let id, let reason)):
                    streams[id]?.detached = reason
                    return .detached(stream: id, reason: reason)
                case .control(.agent(let update)):
                    // Late updates for a tab no longer watched are stale.
                    guard watched.contains(update.tab) else { return nil }
                    agentViews[update.tab, default: Link.Agent.View()].apply(update)
                    return .agent(tab: update.tab)
                case .control(.acted(let id, let error)):
                    actions.removeValue(forKey: id)?.resume(returning: error)
                    return nil
                case .control(let other):
                    return .error("unexpected message from the Mac: \(other)")
                case .frame(let frame):
                    guard let stream = streams[frame.stream] else { return nil }
                    apply(frame, to: stream)
                    return .frames(stream: frame.stream)
                }
            }
            if let event { emit(event) }
        }
    }

    /// Lock held.
    private func apply(_ frame: Link.StreamFrame, to stream: Stream) {
        guard frame.seq == stream.lastSeq + 1 else {
            stream.failure = "frame \(frame.seq) after \(stream.lastSeq)"
            return
        }
        stream.lastSeq = frame.seq
        stream.frames += 1
        stream.lastFrameAt = Date()
        do {
            switch frame.frame {
            case .snapshot(let data):
                stream.replica = try ReplicaTerminal(snapshot: data)
                stream.snapshots += 1
                stream.failure = nil
            case .output(let data):
                guard let replica = stream.replica else { throw Failure("output before a snapshot") }
                replica.write(data)
                stream.bytes += data.count
                stream.unacked += data.count + 16
            case .resize(let cols, let rows, let width, let height):
                guard let replica = stream.replica else { throw Failure("resize before a snapshot") }
                try replica.resize(cols: cols, rows: rows, cellWidth: width, cellHeight: height)
                stream.unacked += 28
            case .closed:
                stream.closed = true
            }
            stream.maxUnacked = max(stream.maxUnacked, stream.unacked)
        } catch {
            stream.failure = "\(error)"
        }
    }

    /// Acknowledge what was applied, so the Mac sends more.
    private func acknowledge(on channel: SecureChannel, generation: Int) async {
        while true {
            let interval = locked { _ackInterval }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            let acks: [(UInt32, UInt64)]? = locked {
                guard generation == self.generation else { return nil }
                var acks: [(UInt32, UInt64)] = []
                for (id, stream) in streams where stream.lastSeq > stream.ackedSeq {
                    acks.append((id, stream.lastSeq))
                    stream.ackedSeq = stream.lastSeq
                    stream.unacked = 0
                }
                return acks
            }
            guard let acks else { return }
            for (id, seq) in acks {
                do { try await channel.send(.control(.ack(stream: id, seq: seq))) } catch { return }
            }
        }
    }

    private func emit(_ event: Event) {
        locked { _onEvent }?(event)
    }

    public static func describe(_ error: Error) -> String {
        if let failure = error as? SecureChannel.Failure { return failure.description }
        if let closed = error as? LinkTransportClosed { return closed.reason }
        if let failure = error as? Relay.Failure { return failure.description }
        return "\(error)"
    }
}
