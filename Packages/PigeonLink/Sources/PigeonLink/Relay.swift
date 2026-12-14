import CryptoKit
import Foundation
import Network

/// The relay (`relay/` in the repository, a Cloudflare Worker): how a
/// paired phone reaches its Mac when the two aren't on one network. The
/// Mac keeps a WebSocket open to its room there and phones connect to the
/// same room; the relay passes Noise records between them, so it sees
/// ciphertext only and the Noise handshake still decides who's who.
///
///   <base>/v1/<room>/mac    the Mac's seat, taken by proving the Mac's
///                           key (`seatProof`); one per room, the newest
///                           proof replaces the old connection
///   <base>/v1/<room>/phone  a phone; "ready" once the Mac is told
///
/// On the Mac's connection each binary message is a session number (u32
/// BE) and a record; text messages are `{"t":"open"|"close","s":n}`. On a
/// phone's, each binary message is a record. relay/src/index.ts is the
/// other side of all this.
public enum Relay {
    /// The relay Pigeon uses unless the user sets another.
    public static let defaultURL = URL(string: "wss://pigeon-relay.ahpx.me")!

    public enum Side: String, Sendable {
        case mac, phone
    }

    /// A Mac's room: the first 16 bytes of SHA-256("pigeon relay room v1"
    /// ‖ key), hex. Not `PairingCode.macID`, which is in every Bonjour
    /// advertisement on the Mac's networks: the room is known only to
    /// those who have the Mac's key (its pairing codes).
    public static func room(for macKey: Data) -> String {
        hex(SHA256.hash(data: roomLabel + macKey).prefix(16))
    }

    /// Relay addresses this app connects to: wss://, or ws:// to this very
    /// device (a relay run locally under test). Plain ws:// to anywhere
    /// else would expose who talks to whom, though not what (Noise).
    public static func accepts(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return false }
        switch components.scheme {
        case "wss": return true
        case "ws": return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
        default: return false
        }
    }

    /// Where one side of `macKey`'s room is on the relay at `base`.
    public static func url(base: URL, macKey: Data, side: Side) -> URL? {
        guard accepts(base), var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(path)/v1/\(room(for: macKey))/\(side.rawValue)"
        return components.url
    }

    /// The Mac's answer to the relay's challenge: HMAC-SHA256 keyed by the
    /// DH of the Mac's key and the relay's one-time key, over the label,
    /// the room and the relay's nonce. Only the holder of the Mac's key can
    /// make it, and it answers this challenge only.
    public static func seatProof(macKey: Curve25519.KeyAgreement.PrivateKey, relayKey: Data,
                                 nonce: Data) throws -> Data {
        let theirs = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: relayKey)
        let shared = try macKey.sharedSecretFromKeyAgreement(with: theirs).withUnsafeBytes { Data($0) }
        // A low-order key gives the all-zero secret: a proof keyed by it
        // proves nothing, so none is made.
        guard shared.contains(where: { $0 != 0 }) else { throw Failure("the relay sent an invalid key") }
        let room = Data(hexBytes(room(for: macKey.publicKey.rawRepresentation)))
        let code = HMAC<SHA256>.authenticationCode(for: seatLabel + room + nonce, using: SymmetricKey(data: shared))
        return Data(code)
    }

    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    /// Why reaching the relay failed, for people (Network.framework's
    /// errors read like "-9816: server closed session with no
    /// notification").
    public static func describe(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.description }
        if let closed = error as? RelaySocket.Closed { return closed.description }
        guard let error = error as? NWError else { return "\(error)" }
        switch error {
        case .dns: return "couldn't look up the relay's address"
        case .tls: return "couldn't make a secure connection to the relay"
        case .posix(let code) where code == .ECONNREFUSED: return "the relay refused the connection"
        case .posix(let code) where code == .ETIMEDOUT: return "the relay didn't answer"
        case .posix(let code) where code == .ENETUNREACH || code == .ENETDOWN || code == .EHOSTUNREACH:
            return "no network"
        default: return "couldn't reach the relay (\(error.localizedDescription))"
        }
    }

    /// What a close from the relay means, for people.
    public static func describe(code: Int?, reason: String) -> String {
        switch code {
        case 4404: return "the Mac isn't connected to the relay"
        case 4409: return "another copy of this Mac took its place on the relay"
        case 4410: return "the Mac left the relay"
        case 4429: return "the relay is turning away connections (too many)"
        case 4401: return "the relay didn't accept this Mac's key"
        case 1000: return reason.isEmpty ? "closed" : reason
        default: return reason.isEmpty ? "the relay closed the connection" : reason
        }
    }

    static let roomLabel = Data("pigeon relay room v1".utf8)
    static let seatLabel = Data("pigeon relay seat v1".utf8)

    static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func hexBytes(_ hex: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex, let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
              let byte = UInt8(hex[index..<next], radix: 16) {
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
