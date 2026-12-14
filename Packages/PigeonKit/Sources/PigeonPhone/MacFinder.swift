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

    /// How long the paths on this network get before the relay is tried
    /// too, counted from when they're known (Bonjour answered, or its
    /// browse gave up): on the Mac's network they connect in milliseconds,
    /// and the relay is the slower path. Counting from the start instead
    /// would have a phone that can only use the code's addresses (no
    /// Bonjour across a VPN) race the relay as Bonjour's browse ends.
    public static let relayGrace: TimeInterval = 0.8
    /// …but the relay is tried by this long after the start whatever
    /// happens on this network.
    public static let relayLatest: TimeInterval = 3

    /// Connect over the first path that works: the Mac's endpoints on this
    /// network (`endpoints`), and a little after them (`relayGrace`) the relay when
    /// the Mac has one. Paths are opened side by side, but only one
    /// handshake at a time reaches the Mac, in the order the paths opened:
    /// a second one would take over the device's link (and its resume
    /// state) on the Mac.
    ///
    /// Only a refusal stops the search: it arrives inside the Welcome,
    /// after a handshake only the real Mac (holding its key) can complete,
    /// so another path to it would say the same. Anything else from a path
    /// (a failed or garbled handshake, a closed connection) may be an
    /// impostor answering for the Mac's id, so the next one is tried.
    ///
    /// `browse: false` skips Bonjour (tests that want the relay or a
    /// given address).
    public static func connect(_ connection: MacConnection, macID: String, hints: [String], relay: URL? = nil,
                               pairingSecret: Data? = nil, resume: Bool,
                               browse: Bool = true) async throws -> Link.Welcome {
        let macKey = connection.macKey.rawRepresentation
        let (paths, opener) = open(macID: macID, hints: hints, relay: relay, macKey: macKey, browse: browse)
        var nearby: Error?
        var relayed: Error?
        defer {
            // Paths still opening, or opened and not used, are closed.
            opener.cancel()
            Task { for await path in paths { if case .opened(let transport, _) = path { transport.close() } } }
        }
        for await path in paths {
            switch path {
            case .failed(let error, let route):
                if route == .relay { relayed = error } else { nearby = error }
            case .opened(let transport, let route):
                do {
                    return try await connection.connect(over: transport, route: route, pairingSecret: pairingSecret,
                                                        resume: resume, timeout: 4)
                } catch SecureChannel.Failure.refused(let reason) {
                    throw SecureChannel.Failure.refused(reason)
                } catch {
                    if route == .relay { relayed = error } else { nearby = error }
                }
            }
        }
        let here = nearby.map(MacConnection.describe) ?? "Mac not found on this network"
        guard let relayed else { throw MacConnection.Failure(here) }
        throw MacConnection.Failure("\(here); through the relay: \(MacConnection.describe(relayed))")
    }

    enum Path {
        case opened(LinkTransport, MacConnection.Route)
        case failed(Error, MacConnection.Route)
    }

    /// Opens every path to the Mac, yielding each as it opens (or fails).
    static func open(macID: String, hints: [String], relay: URL?, macKey: Data,
                     browse: Bool) -> (AsyncStream<Path>, Task<Void, Never>) {
        let (paths, yield) = AsyncStream<Path>.makeStream()
        let (nearbyKnown, known) = AsyncStream<Void>.makeStream()
        let opener = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    let candidates = browse
                        ? await endpoints(macID: macID, hints: hints)
                        : hints.compactMap(endpoint(hostPort:))
                    known.finish()
                    if candidates.isEmpty {
                        yield.yield(.failed(MacConnection.Failure("Mac not found on this network"), .direct))
                    }
                    for candidate in candidates {
                        guard !Task.isCancelled else { return }
                        do {
                            yield.yield(.opened(try await FramedTCPTransport.connect(to: candidate, timeout: 4), .direct))
                        } catch {
                            yield.yield(.failed(error, .direct))
                        }
                    }
                }
                if let relay {
                    group.addTask {
                        do {
                            await withTaskGroup(of: Void.self) { wait in
                                wait.addTask {
                                    for await _ in nearbyKnown {}
                                    try? await Task.sleep(nanoseconds: UInt64(relayGrace * 1_000_000_000))
                                }
                                wait.addTask { try? await Task.sleep(nanoseconds: UInt64(relayLatest * 1_000_000_000)) }
                                await wait.next()
                                wait.cancelAll()
                            }
                            try Task.checkCancellation()
                            yield.yield(.opened(try await RelayTransport.connect(relay: relay, macKey: macKey), .relay))
                        } catch is CancellationError {
                        } catch {
                            yield.yield(.failed(error, .relay))
                        }
                    }
                }
            }
            yield.finish()
        }
        return (paths, opener)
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
