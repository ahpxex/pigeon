import CryptoKit
import Foundation

/// A Noise-encrypted, mutually authenticated channel of `Link.Message`s
/// over any `LinkTransport`.
///
/// The first transport message is `mode(u8) || Noise message 1`; the mode
/// is also bound into the Noise prologue, so changing it in flight breaks
/// the handshake.
public final class SecureChannel: @unchecked Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// The other side isn't who we expected, or isn't paired.
        case notAuthorized
        /// The Mac refused this phone (version mismatch, …).
        case refused(String)
        case protocolError(String)

        public var description: String {
            switch self {
            case .notAuthorized: return "not authorized"
            case .refused(let reason): return reason
            case .protocolError(let what): return "protocol error: \(what)"
            }
        }
    }

    public let transport: LinkTransport
    /// The other side's static public key (raw 32 bytes).
    public let remoteKey: Data
    private let sendLock = AsyncLock()
    private var sendCipher: Noise.CipherState
    private var receiveCipher: Noise.CipherState
    private var decoder = LinkCodec.Decoder()

    private init(transport: LinkTransport, remoteKey: Data,
                 send: Noise.CipherState, receive: Noise.CipherState) {
        self.transport = transport
        self.remoteKey = remoteKey
        self.sendCipher = send
        self.receiveCipher = receive
    }

    // MARK: - Phone side

    /// Connect to a Mac whose static key we know. `pairingSecret` set =
    /// pairing (IKpsk2), otherwise a paired connection (IK).
    public static func connect(
        over transport: LinkTransport,
        macKey: Curve25519.KeyAgreement.PublicKey,
        phoneKey: Curve25519.KeyAgreement.PrivateKey,
        pairingSecret: Data? = nil,
        hello: Link.Hello
    ) async throws -> (SecureChannel, Link.Welcome) {
        do {
            return try await handshake(over: transport, macKey: macKey, phoneKey: phoneKey,
                                       pairingSecret: pairingSecret, hello: hello)
        } catch {
            // Never leave a failed handshake's connection open: the Mac
            // would wait on it.
            transport.close()
            throw error
        }
    }

    private static func handshake(
        over transport: LinkTransport,
        macKey: Curve25519.KeyAgreement.PublicKey,
        phoneKey: Curve25519.KeyAgreement.PrivateKey,
        pairingSecret: Data?,
        hello: Link.Hello
    ) async throws -> (SecureChannel, Link.Welcome) {
        let mode: Link.ConnectMode = pairingSecret == nil ? .connect : .pair
        let handshake = Noise.Handshake(
            pattern: pairingSecret == nil ? .ik : .ikpsk2, initiator: true,
            prologue: Link.prologue(mode: mode), staticKey: phoneKey,
            remoteStatic: macKey, psk: pairingSecret)
        var first = Data([mode.rawValue])
        first.append(try handshake.writeMessage(try JSONEncoder().encode(hello)))
        try await transport.send(first)
        let reply: Data
        do {
            reply = try await transport.receive()
        } catch is LinkTransportClosed {
            // The Mac drops a phone it doesn't know without a word.
            throw Failure.notAuthorized
        }
        let payload: Data
        do {
            payload = try handshake.readMessage(reply)
        } catch {
            throw Failure.notAuthorized
        }
        let welcome: Link.Welcome
        do {
            welcome = try JSONDecoder().decode(Link.Welcome.self, from: payload)
        } catch {
            throw Failure.protocolError("welcome: \(error)")
        }
        if let refusal = welcome.refusal {
            transport.close()
            throw Failure.refused(refusal)
        }
        let (send, receive) = try handshake.split()
        let channel = SecureChannel(transport: transport, remoteKey: macKey.rawRepresentation,
                                    send: send, receive: receive)
        return (channel, welcome)
    }

    // MARK: - Mac side

    /// What the Mac decides once it knows who is connecting.
    public enum Admission {
        case accept(Link.Welcome)
        /// Handshake completes so the phone can read why, then closes.
        case refuse(Link.Welcome)
        /// Close without answering: unknown keys learn nothing.
        case drop
    }

    /// Accept one connection. `pairingSecret` is the secret of the QR code
    /// currently shown, if any; `admit` sees the phone's key, whether this
    /// is a pairing and its hello.
    ///
    /// ⚠️ Pairing (IKpsk2) mixes the secret in at the end of message 2, so
    /// when this returns the phone has NOT yet proven it knows the secret.
    /// It has once its first transport message decrypts (`receive()`
    /// returns): only then may the Mac remember the phone's key.
    public static func accept(
        over transport: LinkTransport,
        macKey: Curve25519.KeyAgreement.PrivateKey,
        pairingSecret: Data?,
        admit: (_ phoneKey: Data, _ pairing: Bool, _ hello: Link.Hello) async -> Admission
    ) async throws -> (SecureChannel, Link.Hello) {
        let first = try await transport.receive()
        guard let modeByte = first.first, let mode = Link.ConnectMode(rawValue: modeByte) else {
            transport.close()
            throw Failure.protocolError("unknown connect mode")
        }
        if mode == .pair && pairingSecret == nil {
            // No code on screen: nobody may pair.
            transport.close()
            throw Failure.notAuthorized
        }
        let handshake = Noise.Handshake(
            pattern: mode == .pair ? .ikpsk2 : .ik, initiator: false,
            prologue: Link.prologue(mode: mode), staticKey: macKey,
            psk: mode == .pair ? pairingSecret : nil)
        let payload: Data
        do {
            payload = try handshake.readMessage(first.dropFirst())
        } catch {
            transport.close()
            throw Failure.notAuthorized
        }
        guard let phoneKey = handshake.remoteStaticKey?.rawRepresentation else {
            transport.close()
            throw Failure.protocolError("no static key")
        }
        guard let hello = try? JSONDecoder().decode(Link.Hello.self, from: payload) else {
            transport.close()
            throw Failure.protocolError("hello")
        }
        switch await admit(phoneKey, mode == .pair, hello) {
        case .drop:
            transport.close()
            throw Failure.notAuthorized
        case .refuse(let welcome):
            // IKpsk2 only proves the secret to the Mac after message 2
            // decrypts on the phone, so a wrong secret ends here too: the
            // phone can't read the refusal and reports not authorized.
            try? await transport.send(try handshake.writeMessage(try JSONEncoder().encode(welcome)))
            transport.close()
            throw Failure.refused(welcome.refusal ?? "refused")
        case .accept(let welcome):
            do {
                try await transport.send(try handshake.writeMessage(try JSONEncoder().encode(welcome)))
            } catch {
                transport.close()
                throw error
            }
            let (send, receive) = try handshake.split()
            let channel = SecureChannel(transport: transport, remoteKey: phoneKey, send: send, receive: receive)
            return (channel, hello)
        }
    }

    // MARK: - Messages

    /// Send one message. Safe from any task: records of one message are
    /// never interleaved with another's.
    public func send(_ message: Link.Message) async throws {
        let records = try LinkCodec.encode(message)
        await sendLock.lock()
        defer { sendLock.unlock() }
        for record in records {
            let sealed = try sendCipher.seal(record)
            try await transport.send(sealed)
        }
    }

    /// The next message. One reader at a time.
    public func receive() async throws -> Link.Message {
        while true {
            let sealed = try await transport.receive()
            let record: Data
            do {
                record = try receiveCipher.open(sealed)
            } catch {
                transport.close()
                throw Failure.protocolError("decrypt")
            }
            if let message = try decoder.feed(record) { return message }
        }
    }

    public func close() { transport.close() }
}

/// A mutex for async code: waiters queue up instead of blocking a thread.
final class AsyncLock: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if held {
                waiters.append(continuation)
                lock.unlock()
            } else {
                held = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    func unlock() {
        lock.lock()
        if waiters.isEmpty {
            held = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}
