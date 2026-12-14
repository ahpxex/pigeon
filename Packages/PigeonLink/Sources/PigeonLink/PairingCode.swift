import CryptoKit
import Foundation

/// What the Mac's pairing QR code carries, as a `pigeon://pair?…` URL:
/// everything a phone needs to find the Mac and prove it saw the code.
///
///   v      protocol version
///   k      the Mac's static X25519 public key (base64url)
///   s      one-time pairing secret, 32 bytes (base64url); the Mac forgets
///          it after one pairing or when the code closes
///   n      the Mac's name
///   lan    host:port pairs the Mac listens on, comma separated (a hint:
///          the phone also browses Bonjour for `id`)
///   relay  the relay's address (optional; `Relay.accepts`: wss://, or
///          ws:// to this device when testing against a local relay)
///
/// The secret makes the code a credential: whoever photographs it can
/// pair until it's used or dismissed.
public struct PairingCode: Equatable, Sendable {
    public var macKey: Data
    public var secret: Data
    public var name: String
    public var lan: [String]
    public var relay: URL?

    public init(macKey: Data, secret: Data, name: String, lan: [String], relay: URL? = nil) {
        self.macKey = macKey; self.secret = secret; self.name = name; self.lan = lan; self.relay = relay
    }

    /// The Mac's stable identity on the network (Bonjour): derived from its
    /// key, so it can't be claimed without the key. (The relay room is
    /// derived differently, `Relay.room`: this id is broadcast.)
    public var macID: String { PairingCode.macID(for: macKey) }

    public static func macID(for key: Data) -> String {
        SHA256.hash(data: key).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The Mac's key as people compare it: the first 80 bits of its id in
    /// five groups of four, uppercase ("A43C-C200-5C7A-4F87-0A2F"). The Mac
    /// shows it next to its code and the phone shows it before pairing from
    /// a link it didn't scan itself, so a link naming a look-alike Mac
    /// (same name, different key) can be told apart.
    public var fingerprint: String { PairingCode.fingerprint(for: macKey) }

    /// The name a code carries, made safe to show: anyone can write a
    /// pigeon://pair link, and a name with line breaks, bidi overrides or
    /// other invisible characters could fake a second line (a fingerprint,
    /// say) or hide what it says. Drops control, format, separator,
    /// private-use and unassigned characters, turns any whitespace into a
    /// single space, and caps it at 64 characters; empty becomes "Mac".
    public static func cleanName(_ raw: String?) -> String {
        var scalars = String.UnicodeScalarView()
        var space = false
        for scalar in (raw ?? "").unicodeScalars {
            if scalar.properties.isWhitespace {
                space = !scalars.isEmpty
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator,
                 .privateUse, .surrogate, .unassigned:
                continue
            default:
                if space { scalars.append(" ") }
                space = false
                scalars.append(scalar)
            }
        }
        let name = String(scalars)
        if name.isEmpty { return "Mac" }
        return name.count > maxNameLength ? String(name.prefix(maxNameLength - 1)) + "…" : name
    }

    public static let maxNameLength = 64

    public static func fingerprint(for key: Data) -> String {
        let hex = Array(macID(for: key).uppercased().prefix(20))
        return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0..<$0 + 4]) }.joined(separator: "-")
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "pigeon"
        components.host = "pair"
        var items = [
            URLQueryItem(name: "v", value: String(Link.version)),
            URLQueryItem(name: "k", value: macKey.base64URL),
            URLQueryItem(name: "s", value: secret.base64URL),
            URLQueryItem(name: "n", value: name),
        ]
        if !lan.isEmpty { items.append(URLQueryItem(name: "lan", value: lan.joined(separator: ","))) }
        if let relay { items.append(URLQueryItem(name: "relay", value: relay.absoluteString)) }
        components.queryItems = items
        return components.url!
    }

    public enum Problem: Error, Equatable {
        case notAPigeonCode
        case newerVersion(Int)
        case malformed(String)
    }

    public init(url: URL) throws {
        guard url.scheme == "pigeon", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { throw Problem.notAPigeonCode }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let version = value("v").flatMap(Int.init) else { throw Problem.malformed("v") }
        guard version <= Link.version else { throw Problem.newerVersion(version) }
        guard let key = value("k").flatMap(Data.init(base64URL:)), key.count == 32,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: key)) != nil
        else { throw Problem.malformed("k") }
        guard let secret = value("s").flatMap(Data.init(base64URL:)), secret.count == 32
        else { throw Problem.malformed("s") }
        let relay = value("relay").flatMap(URL.init(string:))
        if let relay, !Relay.accepts(relay) { throw Problem.malformed("relay must be wss://") }
        self.init(macKey: key, secret: secret, name: PairingCode.cleanName(value("n")),
                  lan: value("lan")?.split(separator: ",").map(String.init) ?? [], relay: relay)
    }
}

extension Data {
    public var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public init?(base64URL string: String) {
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        self.init(base64Encoded: base64)
    }
}
