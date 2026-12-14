import CryptoKit
import Foundation
import Network
import PigeonLink
import SystemConfiguration
import os

/// Lets paired iPhones mirror and type into this Mac's terminals.
/// Off by default; Settings → iPhone.
///
/// - Listens on TCP (all interfaces) and advertises `_pigeon._tcp` over
///   Bonjour with this Mac's id (`PairingCode.macID`) in the TXT record.
///   The port is kept across launches when it's free, so a phone that
///   can't use Bonjour (a VPN between them) finds it where it was.
/// - Everything on the wire is a Noise channel (`SecureChannel`): a phone
///   is admitted only with a key paired before, or while a pairing code
///   is on screen and it proves it scanned that code. Unknown keys get no
///   answer at all.
/// - Pairing codes are one-time: the first phone to pair with one uses
///   it up, and it expires after `pairingLifetime` or when the sheet
///   closes.
/// - Away from the Mac's network, phones come through the relay
///   (MobileService+Relay): the Mac holds a seat in its room there while
///   a phone is paired or a code is showing, and each phone arriving
///   through it goes through the same handshake and admission as one on
///   the LAN.
///
/// This is not the DriverServer, AgentServer or ControlServer and shares
/// nothing with them: those are local-only; this one faces the network,
/// so it has its own authentication end to end.
@MainActor
final class MobileService: ObservableObject {
    static let shared = MobileService()

    static let serviceType = "_pigeon._tcp"
    static let pairingLifetime: TimeInterval = 600
    /// A connection has this long to finish the handshake (and, when
    /// pairing, send its first message).
    static let handshakeDeadline: TimeInterval = 10

    private static let enabledKey = "mobileEnabled"
    private static let portKey = "mobilePort"
    private static let log = Logger(subsystem: "dev.ahpx.pigeon", category: "mobile")

    @Published private(set) var isEnabled: Bool
    @Published private(set) var lastError: String?
    @Published private(set) var port: UInt16?
    @Published private(set) var devices: [MobileIdentity.Device] = []
    /// Ids of devices with a live connection.
    @Published private(set) var connected: Set<String> = []
    @Published private(set) var pairing: Pairing?
    /// The relay seat's state; nil while there's no seat (off, nothing
    /// paired, no relay).
    @Published var relayState: RelaySeat.State?

    struct Pairing: Equatable {
        let code: PairingCode
        let expires: Date
        /// Set once a phone paired with this code (which then can't be
        /// used again).
        var paired: MobileIdentity.Device?
    }

    private(set) var macKey: Curve25519.KeyAgreement.PrivateKey?
    private var listener: NWListener?
    private var links: [String: MobileLink] = [:]
    private var feedListener: UUID?
    private var pairingExpiry: DispatchWorkItem?
    private let queue = DispatchQueue(label: "pigeon.mobile.listener")
    var relaySeat: RelaySeat?
    var relayToken: UUID?
    var relayWatchers: [Any] = []
    /// Bumped by stop(): a handshake that began before can't finish after.
    private var generation = 0
    /// Connections still in their handshake, closed by stop().
    private var handshaking: [ObjectIdentifier: LinkTransport] = [:]

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    /// App launch: bring the service up if the user enabled it.
    func startIfEnabled() {
        guard isEnabled else { return }
        start()
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        isEnabled = enabled
        if enabled { start() } else { stop() }
    }

    /// Agents' approvals, questions and plans are held for a decision
    /// (PermissionBroker) while a paired phone may connect: it can answer
    /// them, as can the tab's banner.
    var takesApprovals: Bool { isEnabled && !devices.isEmpty }

    /// This Mac as phones see it.
    var macName: String {
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        return AppVariant.isDev ? "\(name) (Dev)" : name
    }

    // MARK: - Lifecycle

    private func start() {
        lastError = nil
        do {
            macKey = try MobileIdentity.macKey()
            devices = try MobileIdentity.devices()
        } catch {
            fail(error.localizedDescription)
            return
        }
        if feedListener == nil {
            feedListener = MobileTabFeed.shared.listen { [weak self] tabs in
                self?.links.values.forEach { $0.pushTabs(tabs) }
            }
        }
        if listener == nil {
            let stored = UserDefaults.standard.integer(forKey: Self.portKey)
            listen(on: UInt16(exactly: stored).flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        }
        updateRelay()
    }

    private func stop() {
        generation += 1
        for transport in handshaking.values { transport.close() }
        handshaking.removeAll()
        listener?.cancel()
        listener = nil
        port = nil
        endPairing()
        for link in links.values { link.terminate() }
        links.removeAll()
        connected.removeAll()
        if let feedListener { MobileTabFeed.shared.stopListening(feedListener) }
        feedListener = nil
        updateRelay()
        PermissionBroker.shared.releaseUnlessHolding()
    }

    private func fail(_ message: String) {
        lastError = message
        Self.log.error("\(message, privacy: .public)")
    }

    private func listen(on requested: NWEndpoint.Port) {
        guard let macKey else { return }
        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 20
        }
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: requested)
        } catch {
            fail("Couldn't listen for iPhones: \(error.localizedDescription)")
            return
        }
        let macID = PairingCode.macID(for: macKey.publicKey.rawRepresentation)
        listener.service = NWListener.Service(
            name: macName, type: Self.serviceType, domain: nil,
            txtRecord: NWTXTRecord(["id": macID, "v": String(Link.version)]))
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else { return }
                self.listenerChanged(state, requested: requested)
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func listenerChanged(_ state: NWListener.State, requested: NWEndpoint.Port) {
        switch state {
        case .ready:
            port = listener?.port?.rawValue
            if let port { UserDefaults.standard.set(Int(port), forKey: Self.portKey) }
            Self.log.notice("listening for iPhones on port \(self.port ?? 0)")
        case .failed(let error):
            listener?.cancel()
            listener = nil
            port = nil
            if requested != .any {
                // The port from last time is taken (another app, the other
                // Pigeon variant): any port will do, Bonjour announces it.
                Self.log.notice("port \(requested.rawValue) unavailable (\(error.localizedDescription, privacy: .public)), picking another")
                listen(on: .any)
            } else {
                fail("Couldn't listen for iPhones: \(error.localizedDescription)")
            }
        default:
            break
        }
    }

    // MARK: - Pairing

    /// Show a new pairing code (replacing any current one).
    /// Phones pair over the LAN or, when the Mac has one, the relay.
    func beginPairing() {
        let relay = relayURL
        guard isEnabled, let macKey, port != nil || relay != nil else { return }
        var secret = Data(count: 32)
        let status = secret.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else {
            fail("Couldn't generate a pairing code")
            return
        }
        let lan = port.map { port in LocalAddresses.current().map { $0.hostPort(port) } } ?? []
        let code = PairingCode(macKey: macKey.publicKey.rawRepresentation, secret: secret,
                               name: macName, lan: lan, relay: relay)
        pairing = Pairing(code: code, expires: Date().addingTimeInterval(Self.pairingLifetime))
        pairingExpiry?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.endPairing() }
        pairingExpiry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pairingLifetime, execute: item)
        updateRelay()
    }

    func endPairing() {
        pairingExpiry?.cancel()
        pairingExpiry = nil
        pairing = nil
        updateRelay()
    }

    /// The secret phones may pair with right now.
    private var activeSecret: Data? {
        guard let pairing, pairing.paired == nil, pairing.expires > Date() else { return nil }
        return pairing.code.secret
    }

    // MARK: - Devices

    func unpair(_ id: String) {
        do {
            try MobileIdentity.remove(id: id)
            devices = try MobileIdentity.devices()
        } catch {
            fail(error.localizedDescription)
            return
        }
        links.removeValue(forKey: id)?.terminate()
        connected.remove(id)
        updateRelay()
        PermissionBroker.shared.releaseUnlessHolding()
    }

    // MARK: - Connections

    /// What one handshake decided, carried out of the admit callback.
    private final class Admitted: @unchecked Sendable {
        var pairing = false
        var resumed: [UInt32] = []
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil, !Self.refuseLAN else {
            connection.cancel()
            return
        }
        handle(FramedTCPTransport(connection: connection))
    }

    /// A connection from a phone, on the LAN or through the relay: the
    /// handshake decides whether it's answered at all.
    func handle(_ transport: LinkTransport) {
        guard let macKey, isEnabled else {
            transport.close()
            return
        }
        let secret = activeSecret
        let generation = self.generation
        handshaking[ObjectIdentifier(transport)] = transport
        Task {
            await serve(transport, macKey: macKey, pairingSecret: secret, generation: generation)
            handshaking.removeValue(forKey: ObjectIdentifier(transport))
        }
    }

    private func serve(_ transport: LinkTransport, macKey: Curve25519.KeyAgreement.PrivateKey,
                       pairingSecret: Data?, generation: Int) async {
        // Nobody holds a connection open without finishing the handshake.
        let deadline = Task {
            try await Task.sleep(nanoseconds: UInt64(Self.handshakeDeadline * 1_000_000_000))
            transport.close()
        }
        let admitted = Admitted()
        let channel: SecureChannel
        let hello: Link.Hello
        var first: Link.Message?
        do {
            (channel, hello) = try await SecureChannel.accept(
                over: transport, macKey: macKey, pairingSecret: pairingSecret
            ) { [weak self] phoneKey, pairing, hello in
                guard let self else { return .drop }
                return self.admit(phoneKey: phoneKey, pairing: pairing, hello: hello, into: admitted)
            }
            if admitted.pairing {
                // Only a phone that knows the code's secret can encrypt
                // this: until it arrives, nothing is remembered or sent.
                first = try await channel.receive()
                guard first == .control(.ready) else {
                    deadline.cancel()
                    channel.close()
                    return
                }
            }
        } catch {
            deadline.cancel()
            Self.log.info("connection refused: \(String(describing: error), privacy: .public)")
            return
        }
        deadline.cancel()
        handshaking.removeValue(forKey: ObjectIdentifier(transport))
        // Turned off (or off and on again) while this handshake ran.
        guard generation == self.generation, isEnabled else {
            channel.close()
            return
        }
        let deviceID = channel.remoteKey.base64EncodedString()
        if admitted.pairing {
            guard let pairingSecret,
                  completePairing(key: channel.remoteKey, name: hello.device, secret: pairingSecret)
            else {
                channel.close()
                return
            }
        } else {
            // A phone unpaired while its handshake ran.
            guard devices.contains(where: { $0.id == deviceID }) else {
                channel.close()
                return
            }
            try? MobileIdentity.touch(id: deviceID, name: hello.device)
            devices = (try? MobileIdentity.devices()) ?? devices
        }
        let link = links[deviceID] ?? makeLink(deviceID: deviceID, name: hello.device)
        let live = link.connect(channel, hello: hello, resumed: admitted.resumed)
        connected.insert(deviceID)
        Self.log.notice("phone \(hello.device, privacy: .public) connected")
        await link.run(live, first: first)
        if links[deviceID] === link, !link.isConnected { connected.remove(deviceID) }
    }

    private func admit(phoneKey: Data, pairing: Bool, hello: Link.Hello,
                       into admitted: Admitted) -> SecureChannel.Admission {
        let id = phoneKey.base64EncodedString()
        // Unknown keys learn nothing, not even the versions.
        if !pairing && !devices.contains(where: { $0.id == id }) { return .drop }
        let welcome = Link.Welcome(mac: macName, ghostty: Ghostty.version,
                                   snapshotFormat: Ghostty.snapshotFormat, relay: relayURL)
        if hello.version != Link.version {
            var refusal = welcome
            refusal.refusal = "This iPhone app speaks link version \(hello.version) and the Mac "
                + "version \(Link.version). Update Pigeon on both."
            return .refuse(refusal)
        }
        if hello.ghostty != Ghostty.version || hello.snapshotFormat != Ghostty.snapshotFormat {
            var refusal = welcome
            refusal.refusal = "This iPhone app is built with Ghostty \(hello.ghostty) and the Mac "
                + "with Ghostty \(Ghostty.version). Update Pigeon on both so they match."
            return .refuse(refusal)
        }
        admitted.pairing = pairing
        var accepted = welcome
        if !pairing, let link = links[id] {
            accepted.resumed = link.resumable(hello.resume)
            admitted.resumed = accepted.resumed
        }
        return .accept(accepted)
    }

    /// The phone proved it scanned the code on screen: remember it and use
    /// the code up. Refused when that code is no longer the one showing
    /// (closed, expired, replaced, or used by another phone meanwhile).
    private func completePairing(key: Data, name: String, secret: Data) -> Bool {
        guard activeSecret == secret else { return false }
        do {
            let device = try MobileIdentity.add(key: key, name: name)
            devices = try MobileIdentity.devices()
            pairing?.paired = device
            pairingExpiry?.cancel()
            updateRelay()
            Self.log.notice("paired \(name, privacy: .public)")
            return true
        } catch {
            fail(error.localizedDescription)
            return false
        }
    }

    private func makeLink(deviceID: String, name: String) -> MobileLink {
        let link = MobileLink(deviceID: deviceID, deviceName: name)
        link.onExpired = { [weak self] expired in
            guard let self, self.links[deviceID] === expired else { return }
            self.links.removeValue(forKey: deviceID)
        }
        links[deviceID] = link
        return link
    }
}
