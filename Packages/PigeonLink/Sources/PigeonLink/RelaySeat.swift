import CryptoKit
import Foundation

/// The Mac's seat in its relay room: one WebSocket, kept up while the Mac
/// wants phones to reach it from elsewhere, carrying every phone that
/// connects through the relay as a session of its own (`onSession` hands
/// each one over as a `LinkTransport`, to go through the same handshake
/// and admission as a LAN connection).
///
/// Taking the seat means answering the relay's challenge with the Mac's
/// key (`Relay.seatProof`). A dropped connection is retried with backoff
/// (`retryNow` skips the wait: the network came back, the Mac woke), and
/// its sessions end with it.
public final class RelaySeat: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case connecting
        case seated
        /// Trying again at `retryAt`, after `reason`.
        case waiting(reason: String, retryAt: Date)
        case stopped
    }

    public let base: URL
    private let macKey: Curve25519.KeyAgreement.PrivateKey
    private let onSession: @Sendable (LinkTransport) -> Void
    private let onState: @Sendable (State) -> Void

    private let lock = NSLock()
    private var running: Task<Void, Never>?
    private var pause: Task<Void, Never>?
    private var socket: RelaySocket?
    private var sessions: [UInt32: Session] = [:]
    private var stopped = false
    private var _traffic = Traffic()

    /// Messages over the seat's connections so far: what the Mac sent the
    /// relay (each billed by Cloudflare as 1/20 of a request) and what it
    /// received (phones' records and the relay's notes).
    public struct Traffic: Equatable, Sendable {
        public var sent = 0
        public var received = 0
    }

    public var traffic: Traffic { locked { _traffic } }

    static let keepaliveInterval: TimeInterval = 25
    static let keepaliveTimeout: TimeInterval = 10
    static let connectTimeout: TimeInterval = 15
    static let maxBackoff: TimeInterval = 60

    public init(base: URL, macKey: Curve25519.KeyAgreement.PrivateKey,
                onSession: @escaping @Sendable (LinkTransport) -> Void,
                onState: @escaping @Sendable (State) -> Void) {
        self.base = base
        self.macKey = macKey
        self.onSession = onSession
        self.onState = onState
    }

    public func start() {
        locked {
            guard running == nil, !stopped else { return }
            running = Task { [weak self] in
                guard let self else { return }
                await self.run()
            }
        }
    }

    /// Leave the room: the connection and every session close.
    public func stop() {
        let (task, socket, pause): (Task<Void, Never>?, RelaySocket?, Task<Void, Never>?) = locked {
            stopped = true
            defer { running = nil; self.socket = nil; self.pause = nil }
            return (running, self.socket, self.pause)
        }
        task?.cancel()
        pause?.cancel()
        socket?.close()
        endSessions("the Mac left the relay")
        onState(.stopped)
    }

    /// Reconnect now if waiting to (the network changed, the Mac woke).
    public func retryNow() {
        locked { pause }?.cancel()
    }

    // MARK: The connection

    private func run() async {
        var failures = 0
        while !isStopped {
            onState(.connecting)
            var reason: String
            var displaced = false
            do {
                guard let url = Relay.url(base: base, macKey: macKey.publicKey.rawRepresentation, side: .mac) else {
                    throw Relay.Failure("\(base.absoluteString) isn't a relay address Pigeon uses")
                }
                let socket = try await RelaySocket.open(url, timeout: Self.connectTimeout)
                guard adopt(socket) else { socket.close(); return }
                try await takeSeat(on: socket)
                failures = 0
                onState(.seated)
                socket.keepAlive(every: Self.keepaliveInterval, timeout: Self.keepaliveTimeout)
                try await serve(socket)
                reason = "the relay connection ended"
            } catch let closed as RelaySocket.Closed {
                reason = closed.description
                // Someone else proved this Mac's key since: another copy of
                // its identity. Taking the seat straight back would have
                // the two evict each other forever.
                displaced = closed.code == 4409 || closed.code == 4401
            } catch {
                reason = Relay.describe(error)
            }
            locked { socket = nil }
            endSessions(reason)
            guard !isStopped else { return }
            failures += 1
            let backoff = displaced ? Self.maxBackoff : min(Self.maxBackoff, pow(2, Double(failures - 1)))
            let delay = backoff * Double.random(in: 0.8...1.2)
            onState(.waiting(reason: reason, retryAt: Date().addingTimeInterval(delay)))
            let pause = Task<Void, Never> { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            locked { self.pause = pause }
            await pause.value
        }
    }

    private func adopt(_ socket: RelaySocket) -> Bool {
        locked {
            guard !stopped else { return false }
            self.socket = socket
            return true
        }
    }

    /// Answer the relay's challenge; returns once seated.
    private func takeSeat(on socket: RelaySocket) async throws {
        guard case .text(let text) = try await socket.receive(),
              let challenge = Self.object(text), challenge["t"] as? String == "challenge",
              let key = (challenge["key"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let nonce = (challenge["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }),
              nonce.count == 32
        else { throw Relay.Failure("the relay sent no challenge") }
        let proof = try Relay.seatProof(macKey: macKey, relayKey: key, nonce: nonce)
        try await socket.send(.text(Self.json([
            "t": "prove",
            "key": macKey.publicKey.rawRepresentation.base64EncodedString(),
            "proof": proof.base64EncodedString(),
        ])))
        guard case .text(let answer) = try await socket.receive(), Self.object(answer)?["t"] as? String == "seated"
        else { throw Relay.Failure("the relay didn't seat the Mac") }
    }

    private func serve(_ socket: RelaySocket) async throws {
        while true {
            let message = try await socket.receive()
            locked { _traffic.received += 1 }
            switch message {
            case .binary(let message):
                guard message.count >= 4 else { continue }
                let id = message.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                locked { sessions[id] }?.deliver(message.dropFirst(4))
            case .text(let text):
                guard let note = Self.object(text), let id = (note["s"] as? NSNumber)?.uint32Value else { continue }
                switch note["t"] as? String {
                case "open":
                    let session = Session(id: id, seat: self, socket: socket)
                    let replaced = locked { sessions.updateValue(session, forKey: id) }
                    replaced?.ended("replaced")
                    onSession(session)
                case "close":
                    locked { sessions.removeValue(forKey: id) }?.ended("the phone left")
                default:
                    continue
                }
            }
        }
    }

    // MARK: Sessions

    fileprivate func send(_ record: Data, session id: UInt32, on socket: RelaySocket) async throws {
        var framed = Data(capacity: 4 + record.count)
        framed.appendBE(id)
        framed.append(record)
        locked { _traffic.sent += 1 }
        try await socket.send(.binary(framed))
    }

    fileprivate func close(session: Session) {
        let removed = locked { () -> Bool in
            guard sessions[session.id] === session else { return false }
            sessions.removeValue(forKey: session.id)
            return true
        }
        guard removed else { return }
        let socket = session.socket
        Task { try? await socket.send(.text(Self.json(["t": "close", "s": session.id]))) }
    }

    private func endSessions(_ reason: String) {
        let ended = locked { () -> [Session] in
            defer { sessions.removeAll() }
            return Array(sessions.values)
        }
        for session in ended { session.ended(reason) }
    }

    /// One phone's session over the seat's connection.
    final class Session: LinkTransport, @unchecked Sendable {
        let id: UInt32
        let socket: RelaySocket
        private weak var seat: RelaySeat?
        private let lock = NSLock()
        private var inbox: [Data] = []
        private var inboxBytes = 0
        private var waiter: CheckedContinuation<Data, Error>?
        private var endedWith: String?

        /// What a phone may have sent that the Mac hasn't read yet. Its
        /// traffic is small (input, acknowledgements), and the Mac reads
        /// as it comes; past this the session is ended rather than
        /// buffered without bound.
        static let inboxLimit = 4 << 20

        init(id: UInt32, seat: RelaySeat, socket: RelaySocket) {
            self.id = id
            self.seat = seat
            self.socket = socket
        }

        fileprivate func deliver(_ record: Data) {
            lock.lock()
            guard endedWith == nil else { lock.unlock(); return }
            if let waiter {
                self.waiter = nil
                lock.unlock()
                waiter.resume(returning: Data(record))
                return
            }
            inbox.append(Data(record))
            inboxBytes += record.count
            let over = inboxBytes > Self.inboxLimit
            lock.unlock()
            if over { close() }
        }

        fileprivate func ended(_ reason: String) {
            lock.lock()
            guard endedWith == nil else { lock.unlock(); return }
            endedWith = reason
            let waiter = self.waiter
            self.waiter = nil
            lock.unlock()
            waiter?.resume(throwing: LinkTransportClosed(reason))
        }

        func send(_ message: Data) async throws {
            guard message.count <= Noise.maxMessage else { throw Noise.Failure.messageTooLong }
            if let reason = locked({ endedWith }) { throw LinkTransportClosed(reason) }
            guard let seat else { throw LinkTransportClosed("the Mac left the relay") }
            do {
                try await seat.send(message, session: id, on: socket)
            } catch let closed as RelaySocket.Closed {
                throw LinkTransportClosed(closed.description)
            }
        }

        func receive() async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if !inbox.isEmpty {
                    let record = inbox.removeFirst()
                    inboxBytes -= record.count
                    lock.unlock()
                    continuation.resume(returning: record)
                } else if let endedWith {
                    lock.unlock()
                    continuation.resume(throwing: LinkTransportClosed(endedWith))
                } else if waiter != nil {
                    lock.unlock()
                    continuation.resume(throwing: LinkTransportClosed("one receive at a time"))
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }

        func close() {
            seat?.close(session: self)
            ended("closed")
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    // MARK: Helpers

    private var isStopped: Bool { locked { stopped } }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static func object(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    private static func json(_ object: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }
}
