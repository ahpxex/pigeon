import CryptoKit
import Foundation

/// The Noise Protocol Framework (revision 34), exactly the two handshakes
/// Pigeon uses, on CryptoKit primitives: X25519, ChaCha20-Poly1305, SHA-256.
///
/// - `Noise_IK_25519_ChaChaPoly_SHA256`: a paired phone connecting. The
///   phone knows the Mac's static key (it scanned it); the Mac learns the
///   phone's in the first message and accepts it only if it is paired.
///   Mutual authentication, forward secrecy, one round trip.
/// - `Noise_IKpsk2_25519_ChaChaPoly_SHA256`: pairing. Same, plus the
///   one-time secret from the QR code as the PSK, which proves the phone
///   saw the code; that is what lets the Mac accept a key it never saw.
///
/// Checked byte for byte against the cacophony test vectors
/// (Tests/PigeonLinkTests). Every connection runs a fresh handshake:
/// nothing is resumed, so a recorded session can't be replayed.
public enum Noise {
    public enum Pattern: Sendable {
        case ik
        case ikpsk2

        var protocolName: String {
            switch self {
            case .ik: return "Noise_IK_25519_ChaChaPoly_SHA256"
            case .ikpsk2: return "Noise_IKpsk2_25519_ChaChaPoly_SHA256"
            }
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        /// Authentication failed: wrong key, wrong PSK, tampered or
        /// replayed message.
        case decrypt
        case malformed
        case outOfOrder
        case nonceExhausted
        case messageTooLong
    }

    /// The largest Noise message (ciphertext, tag included).
    public static let maxMessage = 65535
    static let tagLength = 16
    static let dhLength = 32
    static let hashLength = 32

    // MARK: - Cipher state

    /// A key and a nonce counter. Transport messages use one per direction.
    public struct CipherState: Sendable {
        var key: SymmetricKey?
        var nonce: UInt64 = 0

        var hasKey: Bool { key != nil }

        static func nonceBytes(_ n: UInt64) -> ChaChaPoly.Nonce {
            var bytes = [UInt8](repeating: 0, count: 12)
            for index in 0..<8 { bytes[4 + index] = UInt8(truncatingIfNeeded: n >> (8 * index)) }
            return try! ChaChaPoly.Nonce(data: bytes)
        }

        mutating func encrypt(ad: Data, _ plaintext: Data) throws -> Data {
            guard let key else { return plaintext }
            // 2^64 - 1 is reserved; nobody sends that many messages, but a
            // wrapped counter would reuse a nonce, so refuse.
            guard nonce < UInt64.max else { throw Failure.nonceExhausted }
            let box = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.nonceBytes(nonce), authenticating: ad)
            nonce += 1
            return box.ciphertext + box.tag
        }

        mutating func decrypt(ad: Data, _ ciphertext: Data) throws -> Data {
            guard let key else { return ciphertext }
            guard nonce < UInt64.max else { throw Failure.nonceExhausted }
            guard ciphertext.count >= Noise.tagLength else { throw Failure.decrypt }
            let split = ciphertext.index(ciphertext.endIndex, offsetBy: -Noise.tagLength)
            do {
                let box = try ChaChaPoly.SealedBox(
                    nonce: Self.nonceBytes(nonce),
                    ciphertext: ciphertext[ciphertext.startIndex..<split],
                    tag: ciphertext[split...])
                let plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
                nonce += 1
                return plaintext
            } catch {
                throw Failure.decrypt
            }
        }

        /// Encrypt one transport message (no associated data).
        public mutating func seal(_ plaintext: Data) throws -> Data {
            guard plaintext.count + Noise.tagLength <= Noise.maxMessage else { throw Failure.messageTooLong }
            return try encrypt(ad: Data(), plaintext)
        }

        /// Decrypt one transport message, in order.
        public mutating func open(_ ciphertext: Data) throws -> Data {
            guard ciphertext.count <= Noise.maxMessage else { throw Failure.messageTooLong }
            return try decrypt(ad: Data(), ciphertext)
        }
    }

    // MARK: - Symmetric state

    struct SymmetricState {
        var ck: Data
        var h: Data
        var cipher = CipherState()

        init(protocolName: String) {
            let name = Data(protocolName.utf8)
            if name.count <= Noise.hashLength {
                h = name + Data(repeating: 0, count: Noise.hashLength - name.count)
            } else {
                h = Data(SHA256.hash(data: name))
            }
            ck = h
        }

        mutating func mixHash(_ data: Data) {
            h = Data(SHA256.hash(data: h + data))
        }

        mutating func mixKey(_ input: Data) {
            let (ck, k) = Noise.hkdf2(chainingKey: ck, input: input)
            self.ck = ck
            cipher = CipherState(key: SymmetricKey(data: k))
        }

        mutating func mixKeyAndHash(_ input: Data) {
            let (ck, temp, k) = Noise.hkdf3(chainingKey: ck, input: input)
            self.ck = ck
            mixHash(temp)
            cipher = CipherState(key: SymmetricKey(data: k))
        }

        mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
            let ciphertext = try cipher.encrypt(ad: h, plaintext)
            mixHash(ciphertext)
            return ciphertext
        }

        mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
            let plaintext = try cipher.decrypt(ad: h, ciphertext)
            mixHash(ciphertext)
            return plaintext
        }

        func split() -> (CipherState, CipherState) {
            let (k1, k2) = Noise.hkdf2(chainingKey: ck, input: Data())
            return (CipherState(key: SymmetricKey(data: k1)), CipherState(key: SymmetricKey(data: k2)))
        }
    }

    static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func hkdf2(chainingKey: Data, input: Data) -> (Data, Data) {
        let temp = hmac(chainingKey, input)
        let out1 = hmac(temp, Data([1]))
        let out2 = hmac(temp, out1 + Data([2]))
        return (out1, out2)
    }

    static func hkdf3(chainingKey: Data, input: Data) -> (Data, Data, Data) {
        let temp = hmac(chainingKey, input)
        let out1 = hmac(temp, Data([1]))
        let out2 = hmac(temp, out1 + Data([2]))
        let out3 = hmac(temp, out2 + Data([3]))
        return (out1, out2, out3)
    }

    static func dh(_ privateKey: Curve25519.KeyAgreement.PrivateKey,
                   _ publicKey: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        do {
            let secret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
            return secret.withUnsafeBytes { Data($0) }
        } catch {
            // A low-order public key: nothing honest sends one.
            throw Failure.malformed
        }
    }

    // MARK: - Handshake

    /// One IK / IKpsk2 handshake. The initiator (phone) writes message 1
    /// and reads message 2; the responder (Mac) the other way round. After
    /// that, `split()` gives the transport ciphers.
    public final class Handshake {
        public let pattern: Pattern
        public let isInitiator: Bool
        private var symmetric: SymmetricState
        private let s: Curve25519.KeyAgreement.PrivateKey
        private var e: Curve25519.KeyAgreement.PrivateKey?
        private var rs: Curve25519.KeyAgreement.PublicKey?
        private var re: Curve25519.KeyAgreement.PublicKey?
        private let psk: Data?
        private var step = 0
        /// Fixed ephemeral keys, for test vectors only.
        private var presetEphemeral: Curve25519.KeyAgreement.PrivateKey?

        /// - Parameters:
        ///   - remoteStatic: the responder's static key; required for the
        ///     initiator (IK pre-message), nil for the responder.
        ///   - psk: 32 bytes, required for IKpsk2.
        public init(pattern: Pattern, initiator: Bool, prologue: Data,
                    staticKey: Curve25519.KeyAgreement.PrivateKey,
                    remoteStatic: Curve25519.KeyAgreement.PublicKey? = nil,
                    psk: Data? = nil,
                    ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil) {
            precondition(!initiator || remoteStatic != nil, "IK initiator needs the responder's static key")
            precondition(pattern == .ik || psk?.count == 32, "IKpsk2 needs a 32-byte PSK")
            self.pattern = pattern
            self.isInitiator = initiator
            self.s = staticKey
            self.rs = remoteStatic
            self.psk = pattern == .ikpsk2 ? psk : nil
            self.presetEphemeral = ephemeral
            symmetric = SymmetricState(protocolName: pattern.protocolName)
            symmetric.mixHash(prologue)
            // Pre-message "<- s": the responder's static key.
            let responderStatic = initiator ? remoteStatic! : staticKey.publicKey
            symmetric.mixHash(responderStatic.rawRepresentation)
        }

        public var isComplete: Bool { step >= 2 }
        /// The other side's static key, once known (for the responder:
        /// after reading message 1).
        public var remoteStaticKey: Curve25519.KeyAgreement.PublicKey? { rs }
        public var handshakeHash: Data { symmetric.h }

        private func makeEphemeral() -> Curve25519.KeyAgreement.PrivateKey {
            if let preset = presetEphemeral { presetEphemeral = nil; return preset }
            return Curve25519.KeyAgreement.PrivateKey()
        }

        /// "e": send our ephemeral key.
        private func writeE(into out: inout Data) {
            let ephemeral = makeEphemeral()
            e = ephemeral
            let pub = ephemeral.publicKey.rawRepresentation
            out += pub
            symmetric.mixHash(pub)
            if psk != nil { symmetric.mixKey(pub) }
        }

        private func readE(_ message: Data, at offset: inout Int) throws {
            guard message.count - offset >= Noise.dhLength else { throw Failure.malformed }
            let start = message.startIndex + offset
            let pub = message[start..<start + Noise.dhLength]
            offset += Noise.dhLength
            re = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pub)
            guard re != nil else { throw Failure.malformed }
            symmetric.mixHash(Data(pub))
            if psk != nil { symmetric.mixKey(Data(pub)) }
        }

        /// Write the next handshake message carrying `payload`.
        public func writeMessage(_ payload: Data = Data()) throws -> Data {
            var out = Data()
            switch (step, isInitiator) {
            case (0, true):
                // -> e, es, s, ss
                writeE(into: &out)
                symmetric.mixKey(try Noise.dh(e!, rs!))
                out += try symmetric.encryptAndHash(s.publicKey.rawRepresentation)
                symmetric.mixKey(try Noise.dh(s, rs!))
            case (1, false):
                // <- e, ee, se [, psk]
                writeE(into: &out)
                symmetric.mixKey(try Noise.dh(e!, re!))
                symmetric.mixKey(try Noise.dh(e!, rs!))
                if let psk { symmetric.mixKeyAndHash(psk) }
            default:
                throw Failure.outOfOrder
            }
            out += try symmetric.encryptAndHash(payload)
            guard out.count <= Noise.maxMessage else { throw Failure.messageTooLong }
            step += 1
            return out
        }

        /// Read the next handshake message; returns its payload.
        public func readMessage(_ message: Data) throws -> Data {
            guard message.count <= Noise.maxMessage else { throw Failure.messageTooLong }
            var offset = 0
            switch (step, isInitiator) {
            case (0, false):
                // -> e, es, s, ss
                try readE(message, at: &offset)
                symmetric.mixKey(try Noise.dh(s, re!))
                let sealedLength = Noise.dhLength + (symmetric.cipher.hasKey ? Noise.tagLength : 0)
                guard message.count - offset >= sealedLength else { throw Failure.malformed }
                let start = message.startIndex + offset
                let staticKey = try symmetric.decryptAndHash(Data(message[start..<start + sealedLength]))
                offset += sealedLength
                guard let remote = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: staticKey) else {
                    throw Failure.malformed
                }
                rs = remote
                symmetric.mixKey(try Noise.dh(s, remote))
            case (1, true):
                // <- e, ee, se [, psk]
                try readE(message, at: &offset)
                symmetric.mixKey(try Noise.dh(e!, re!))
                symmetric.mixKey(try Noise.dh(s, re!))
                if let psk { symmetric.mixKeyAndHash(psk) }
            default:
                throw Failure.outOfOrder
            }
            let payload = try symmetric.decryptAndHash(Data(message.suffix(from: message.startIndex + offset)))
            step += 1
            return payload
        }

        /// Transport ciphers: (send, receive) from this side's view.
        public func split() throws -> (send: CipherState, receive: CipherState) {
            guard isComplete else { throw Failure.outOfOrder }
            let (c1, c2) = symmetric.split()
            return isInitiator ? (c1, c2) : (c2, c1)
        }
    }
}
