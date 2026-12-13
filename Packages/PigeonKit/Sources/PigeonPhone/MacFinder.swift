import Foundation
import Network
import PigeonLink

/// Where to reach a paired Mac, best first: the Bonjour service whose TXT
/// `id` is the Mac's id (it follows the Mac across networks and DHCP
/// leases), then the addresses the pairing code listed (when Bonjour
/// can't cross, e.g. a VPN in between).
///
/// Browsing needs the local network permission on iOS, and
/// `NSBonjourServices` listing `_pigeon._tcp`.
public enum MacFinder {
    public static let serviceType = "_pigeon._tcp"

    public static func endpoints(macID: String, hints: [String],
                                 browseFor timeout: TimeInterval = 1.5) async -> [NWEndpoint] {
        var found = await browse(macID: macID, timeout: timeout)
        for hint in hints {
            if let endpoint = endpoint(hostPort: hint) { found.append(endpoint) }
        }
        return found
    }

    /// "host:port" or "[v6]:port".
    public static func endpoint(hostPort: String) -> NWEndpoint? {
        guard let colon = hostPort.lastIndex(of: ":"),
              let port = NWEndpoint.Port(String(hostPort[hostPort.index(after: colon)...]))
        else { return nil }
        var host = String(hostPort[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: port)
    }

    /// The Bonjour service for `macID`, if one shows up in time (returns
    /// as soon as it does).
    static func browse(macID: String, timeout: TimeInterval) async -> [NWEndpoint] {
        let queue = DispatchQueue(label: "pigeon.phone.browse")
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: .tcp)
        /// Only touched on `queue` (every handler below runs there).
        final class Outcome: @unchecked Sendable { var done = false }
        let outcome = Outcome()
        return await withCheckedContinuation { (continuation: CheckedContinuation<[NWEndpoint], Never>) in
            let finish: @Sendable ([NWEndpoint]) -> Void = { endpoints in
                guard !outcome.done else { return }
                outcome.done = true
                browser.cancel()
                continuation.resume(returning: endpoints)
            }
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    if case .bonjour(let txt) = result.metadata, txt["id"] == macID {
                        finish([result.endpoint])
                        return
                    }
                }
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .failed, .cancelled: finish([])
                default: break
                }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish([]) }
        }
    }

    /// Connect over the first endpoint that works. Refusals (the Mac
    /// answered and said no) stop the search: another path to the same Mac
    /// would say the same.
    public static func connect(_ connection: MacConnection, macID: String, hints: [String],
                               pairingSecret: Data? = nil, resume: Bool) async throws -> Link.Welcome {
        let candidates = await endpoints(macID: macID, hints: hints)
        guard !candidates.isEmpty else { throw MacConnection.Failure("Mac not found on this network") }
        var lastError: Error = MacConnection.Failure("Mac not found on this network")
        for endpoint in candidates {
            do {
                return try await connection.connect(to: endpoint, pairingSecret: pairingSecret, resume: resume,
                                                    timeout: 4)
            } catch let failure as SecureChannel.Failure {
                throw failure
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}

/// A Mac this phone paired with, as the phone remembers it. The phone's
/// own key for it is kept separately (the Keychain on iOS).
public struct PairedMac: Codable, Equatable, Identifiable, Sendable {
    /// `PairingCode.macID`: derived from the Mac's key.
    public var id: String
    public var name: String
    /// The Mac's static X25519 public key.
    public var macKey: Data
    /// Addresses from the pairing code, tried after Bonjour.
    public var lan: [String]
    public var relay: URL?
    public var pairedAt: Date

    public init(code: PairingCode, name: String? = nil, pairedAt: Date = Date()) {
        self.id = code.macID
        self.name = name ?? code.name
        self.macKey = code.macKey
        self.lan = code.lan
        self.relay = code.relay
        self.pairedAt = pairedAt
    }
}
