import Foundation

/// The phone's path to its Mac through the relay: a WebSocket to the
/// Mac's room, each binary message one Noise record. Opened only once the
/// relay says the Mac has been told (`ready`); when the Mac isn't
/// connected to the relay, opening fails with that reason.
public final class RelayTransport: LinkTransport, @unchecked Sendable {
    private let socket: RelaySocket

    private init(socket: RelaySocket) {
        self.socket = socket
    }

    /// Ping interval and how long a pong may take: a phone's link can be
    /// quiet for long stretches (nothing on screen changing), and a path
    /// that died meanwhile should be noticed in well under a minute.
    static let keepaliveInterval: TimeInterval = 25
    static let keepaliveTimeout: TimeInterval = 10

    public static func connect(relay base: URL, macKey: Data, timeout: TimeInterval = 10) async throws -> RelayTransport {
        guard let url = Relay.url(base: base, macKey: macKey, side: .phone) else {
            throw Relay.Failure("the relay address \(base.absoluteString) isn't one Pigeon uses")
        }
        let started = Date()
        let socket: RelaySocket
        do {
            socket = try await RelaySocket.open(url, timeout: timeout)
        } catch {
            throw Relay.Failure(Relay.describe(error))
        }
        // The relay answers at once (ready, or a close saying why not), so
        // what's left of the timeout covers it.
        let ready = Task {
            try await Task.sleep(nanoseconds: UInt64(max(1, timeout - Date().timeIntervalSince(started)) * 1_000_000_000))
            socket.close()
        }
        defer { ready.cancel() }
        do {
            while true {
                if case .text(let text) = try await socket.receive(), Self.isReady(text) { break }
            }
        } catch let closed as RelaySocket.Closed {
            throw Relay.Failure(closed.description)
        }
        socket.keepAlive(every: keepaliveInterval, timeout: keepaliveTimeout)
        return RelayTransport(socket: socket)
    }

    static func isReady(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["t"] as? String == "ready"
    }

    public func send(_ message: Data) async throws {
        guard message.count <= Noise.maxMessage else { throw Noise.Failure.messageTooLong }
        do {
            try await socket.send(.binary(message))
        } catch let closed as RelaySocket.Closed {
            throw LinkTransportClosed(closed.description)
        }
    }

    public func receive() async throws -> Data {
        do {
            while true {
                if case .binary(let record) = try await socket.receive() { return record }
            }
        } catch let closed as RelaySocket.Closed {
            throw LinkTransportClosed(closed.description)
        }
    }

    public func close() {
        socket.close()
    }
}
