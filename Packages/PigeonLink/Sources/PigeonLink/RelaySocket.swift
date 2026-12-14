import Foundation
import Network

/// A WebSocket to the relay (Network.framework), for both sides: the
/// phone's `RelayTransport` and the Mac's `RelaySeat`.
///
/// A close frame from the relay ends the connection then and there: the
/// relay may take a while to drop TCP after its close (workerd does for
/// hibernated sockets), and nothing more can come anyway.
final class RelaySocket: @unchecked Sendable {
    enum Message: Equatable {
        case text(String)
        case binary(Data)
    }

    /// The relay closed the connection (`code` from its close frame), or
    /// the connection ended without one (`code` nil).
    struct Closed: Error, CustomStringConvertible {
        let code: Int?
        let reason: String
        var description: String { Relay.describe(code: code, reason: reason) }
    }

    /// Records are at most `Noise.maxMessage`; the Mac's carry a session
    /// number in front.
    static let maxMessage = Noise.maxMessage + 64

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "pigeon.link.relay")
    private let lock = NSLock()
    private var closedWith: Closed?
    private var keepalive: Task<Void, Never>?

    private init(connection: NWConnection) {
        self.connection = connection
    }

    /// Connect and wait until the WebSocket is up (or fails).
    static func open(_ url: URL, timeout: TimeInterval) async throws -> RelaySocket {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        let parameters = NWParameters(tls: url.scheme == "wss" ? NWProtocolTLS.Options() : nil, tcp: tcp)
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = maxMessage
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        let socket = RelaySocket(connection: NWConnection(to: .url(url), using: parameters))
        try await socket.start(timeout: timeout)
        return socket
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
                    // No route (offline, DNS failing): fail now rather than
                    // wait for the network; callers retry on their terms.
                    once.run { continuation.resume(throwing: error) }
                    connection.cancel()
                case .cancelled:
                    once.run { continuation.resume(throwing: Closed(code: nil, reason: "cancelled")) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [connection] in
                once.run {
                    connection.cancel()
                    continuation.resume(throwing: Closed(code: nil, reason: "timed out"))
                }
            }
        }
    }

    func send(_ message: Message) async throws {
        if let closed = locked({ closedWith }) { throw closed }
        let (opcode, data): (NWProtocolWebSocket.Opcode, Data) = switch message {
        case .text(let text): (.text, Data(text.utf8))
        case .binary(let data): (.binary, data)
        }
        let context = NWConnection.ContentContext(identifier: "message",
                                                  metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true,
                            completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// The next text or binary message; throws `Closed` once it's over.
    func receive() async throws -> Message {
        while true {
            if let closed = locked({ closedWith }) { throw closed }
            let (data, metadata, error) = await withCheckedContinuation { continuation in
                connection.receiveMessage { data, context, _, error in
                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata
                    continuation.resume(returning: (data, metadata, error))
                }
            }
            if let metadata {
                switch metadata.opcode {
                case .binary:
                    return .binary(data ?? Data())
                case .text:
                    return .text(String(decoding: data ?? Data(), as: UTF8.self))
                case .close:
                    throw finish(Closed(code: Self.code(metadata.closeCode),
                                        reason: String(decoding: data ?? Data(), as: UTF8.self)))
                default:
                    continue
                }
            }
            throw finish(Closed(code: nil, reason: error.map { "\($0)" } ?? "the connection ended"))
        }
    }

    /// Ping every `interval`; no pong within `timeout` ends the connection
    /// (a dead path that TCP would take minutes to notice). Pings are
    /// answered by the relay's runtime without waking it.
    func keepAlive(every interval: TimeInterval, timeout: TimeInterval) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                if await !self.ping(timeout: timeout) {
                    _ = self.finish(Closed(code: nil, reason: "the relay stopped answering"))
                    return
                }
            }
        }
        locked { keepalive = task }
    }

    private func ping(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = Once()
            let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
            metadata.setPongHandler(queue) { error in
                once.run { continuation.resume(returning: error == nil) }
            }
            let context = NWConnection.ContentContext(identifier: "ping", metadata: [metadata])
            connection.send(content: Data(), contentContext: context, isComplete: true,
                            completion: .contentProcessed { error in
                if error != nil { once.run { continuation.resume(returning: false) } }
            })
            queue.asyncAfter(deadline: .now() + timeout) {
                once.run { continuation.resume(returning: false) }
            }
        }
    }

    func close() {
        _ = finish(Closed(code: 1000, reason: "closed"))
    }

    /// Ends the connection (once) and returns how it ended.
    private func finish(_ closed: Closed) -> Closed {
        let (first, task): (Closed, Task<Void, Never>?) = locked {
            if let closedWith { return (closedWith, nil) }
            closedWith = closed
            defer { keepalive = nil }
            return (closed, keepalive)
        }
        task?.cancel()
        connection.cancel()
        return first
    }

    private static func code(_ code: NWProtocolWebSocket.CloseCode) -> Int {
        switch code {
        case .protocolCode(let known): Int(known.rawValue)
        case .applicationCode(let value), .privateCode(let value): Int(value)
        @unknown default: 1006
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
