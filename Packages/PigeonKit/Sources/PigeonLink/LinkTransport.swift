import Foundation
import Network

/// A reliable, ordered channel of discrete messages (each at most
/// `Noise.maxMessage` bytes): a LAN TCP connection, a relay WebSocket, a
/// punched path. The Noise channel runs on top; transports see only
/// ciphertext.
public protocol LinkTransport: AnyObject, Sendable {
    func send(_ message: Data) async throws
    /// The next message; throws `LinkTransportClosed` once the peer is gone.
    func receive() async throws -> Data
    func close()
}

public struct LinkTransportClosed: Error, Equatable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
}

/// Messages over a TCP stream, each prefixed with its length (u16 BE), the
/// framing the Noise specification suggests.
public final class FramedTCPTransport: LinkTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "pigeon.link.tcp")

    /// Wrap a connection that is ready, or will be: send/receive wait.
    public init(connection: NWConnection) {
        self.connection = connection
        if connection.state == .setup { connection.start(queue: queue) }
    }

    /// Connect and wait until the connection is ready (or fails).
    public static func connect(to endpoint: NWEndpoint, timeout: TimeInterval = 10) async throws -> FramedTCPTransport {
        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 20
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        let transport = FramedTCPTransport(unstarted: connection)
        try await transport.start(timeout: timeout)
        return transport
    }

    private init(unstarted connection: NWConnection) {
        self.connection = connection
    }

    private func start(timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once()
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case .failed(let error):
                    once.run { continuation.resume(throwing: error) }
                case .waiting(let error):
                    // No route yet (Wi-Fi off, host asleep): treat as
                    // failure so the caller can try the next path.
                    once.run { continuation.resume(throwing: error) }
                    connection.cancel()
                case .cancelled:
                    once.run { continuation.resume(throwing: LinkTransportClosed("cancelled")) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [connection] in
                once.run {
                    connection.cancel()
                    continuation.resume(throwing: LinkTransportClosed("timed out"))
                }
            }
        }
    }

    public func send(_ message: Data) async throws {
        guard message.count <= Noise.maxMessage else { throw Noise.Failure.messageTooLong }
        var framed = Data()
        framed.appendBE(UInt16(message.count))
        framed.append(message)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    public func receive() async throws -> Data {
        let header = try await read(exactly: 2)
        let length = Int(header[header.startIndex]) << 8 | Int(header[header.startIndex + 1])
        return length == 0 ? Data() : try await read(exactly: length)
    }

    private func read(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(throwing: LinkTransportClosed(isComplete ? "peer closed" : "short read"))
                }
            }
        }
    }

    public func close() {
        connection.cancel()
    }
}

/// Two connected in-memory transports, for tests.
public final class MemoryTransport: LinkTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false
    private weak var peer: MemoryTransport?

    public static func pair() -> (MemoryTransport, MemoryTransport) {
        let a = MemoryTransport(), b = MemoryTransport()
        a.peer = b; b.peer = a
        return (a, b)
    }

    fileprivate func deliver(_ message: Data) {
        lock.lock()
        if let waiter = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: message)
        } else {
            inbox.append(message)
            lock.unlock()
        }
    }

    fileprivate func peerClosed() {
        lock.lock()
        closed = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(throwing: LinkTransportClosed("peer closed")) }
    }

    public func send(_ message: Data) async throws {
        guard !isClosed, let peer else { throw LinkTransportClosed("closed") }
        peer.deliver(message)
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    public func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !inbox.isEmpty {
                let message = inbox.removeFirst()
                lock.unlock()
                continuation.resume(returning: message)
            } else if closed {
                lock.unlock()
                continuation.resume(throwing: LinkTransportClosed("closed"))
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    public func close() {
        peerClosed()
        peer?.peerClosed()
    }
}

/// Runs a closure at most once, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        lock.unlock()
        body()
    }
}
