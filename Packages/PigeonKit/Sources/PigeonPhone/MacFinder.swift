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

    /// Bonjour services advertising `macID`, every one seen in time.
    ///
    /// The id isn't a secret (it is in every advertisement), so anyone on
    /// the network can advertise it too; only the Noise handshake with the
    /// Mac's key proves which one is real. So all matches are collected
    /// rather than the first: once one appears, the browse waits
    /// `settle` longer for others instead of letting the first (possibly
    /// an impostor's) shadow the rest.
    static func browse(macID: String, timeout: TimeInterval, settle: TimeInterval = 0.3) async -> [NWEndpoint] {
        let queue = DispatchQueue(label: "pigeon.phone.browse")
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: .tcp)
        /// Only touched on `queue` (every handler below runs there).
        final class Outcome: @unchecked Sendable {
            var done = false
            var settling = false
            var matches: [NWEndpoint] = []
        }
        let outcome = Outcome()
        return await withCheckedContinuation { (continuation: CheckedContinuation<[NWEndpoint], Never>) in
            let finish: @Sendable () -> Void = {
                guard !outcome.done else { return }
                outcome.done = true
                browser.cancel()
                continuation.resume(returning: outcome.matches)
            }
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    guard case .bonjour(let txt) = result.metadata, txt["id"] == macID,
                          !outcome.matches.contains(result.endpoint)
                    else { continue }
                    outcome.matches.append(result.endpoint)
                }
                if !outcome.matches.isEmpty, !outcome.settling {
                    outcome.settling = true
                    queue.asyncAfter(deadline: .now() + settle) { finish() }
                }
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .failed, .cancelled: finish()
                default: break
                }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish() }
        }
    }

    /// Connect over the first endpoint that works. Only a refusal stops
    /// the search: it arrives inside the Welcome, after a handshake only
    /// the real Mac (holding its key) can complete, so another path to it
    /// would say the same. Anything else from an endpoint (a failed or
    /// garbled handshake, a closed connection) may be an impostor
    /// answering for the Mac's id, so the next candidate is tried.
    public static func connect(_ connection: MacConnection, macID: String, hints: [String],
                               pairingSecret: Data? = nil, resume: Bool) async throws -> Link.Welcome {
        let candidates = await endpoints(macID: macID, hints: hints)
        guard !candidates.isEmpty else { throw MacConnection.Failure("Mac not found on this network") }
        var lastError: Error = MacConnection.Failure("Mac not found on this network")
        for endpoint in candidates {
            do {
                return try await connection.connect(to: endpoint, pairingSecret: pairingSecret, resume: resume,
                                                    timeout: 4)
            } catch SecureChannel.Failure.refused(let reason) {
                throw SecureChannel.Failure.refused(reason)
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
