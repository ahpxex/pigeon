import CryptoKit
import Foundation
import PigeonLink
import PigeonPhone

/// The paired Macs and pairing new ones.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var sessions: [MacSession] = []
    @Published var pairing: PairingState = .idle
    /// Set when a pairing link arrives (opened, scanned, pasted), so the UI
    /// can show progress wherever the user is.
    @Published var showPairing = false
    /// Navigation: the Mac and tab shown.
    @Published var path: [Route] = []

    enum Route: Hashable {
        case mac(String)
        case tab(mac: String, tab: String)
    }

    func session(_ id: String) -> MacSession? { sessions.first { $0.id == id } }

    enum PairingState: Equatable {
        case idle
        case working(String)
        case failed(String)
        case paired(String)
        /// A code that arrived as a link from outside the app, waiting for
        /// the user to say it's their Mac.
        case confirm(PairingCode)
    }

    private var active = false

    init() {
        for mac in MacStore.load() {
            guard let key = MacStore.phoneKey(for: mac.id),
                  let macKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: mac.macKey)
            else { continue }
            let connection = MacConnection(phoneKey: key, macKey: macKey, hello: MacSession.hello())
            sessions.append(MacSession(mac: mac, connection: connection))
        }
    }

    // MARK: Lifecycle

    func becameActive() {
        active = true
        sessions.forEach { $0.start() }
    }

    func wentToBackground() {
        active = false
        sessions.forEach { $0.stop() }
    }

    // MARK: Pairing

    /// A `pigeon://pair?…` link opened from outside the app (another app,
    /// a web page, the Camera app). Anything can open such a link, and a
    /// phone paired with a stranger's "Mac" would send it what the user
    /// types, so it only asks: the user confirms (`confirmPairing`) after
    /// comparing the name and fingerprint with their Mac's.
    func offer(link: String) {
        guard let code = parse(link) else { return }
        pairing = .confirm(code)
        showPairing = true
    }

    /// Pair with the code the user is confirming.
    func confirmPairing() async {
        guard case .confirm(let code) = pairing else { return }
        await pair(code: code)
    }

    /// A code the user scanned or pasted in the pairing screen: that is
    /// the user's own act, so it pairs right away.
    func pair(link: String) async {
        guard let code = parse(link) else { return }
        await pair(code: code)
    }

    private func parse(_ link: String) -> PairingCode? {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let code = try? PairingCode(url: url) else {
            pairing = .failed("That isn't a Pigeon pairing code. On the Mac: Settings → iPhone → Pair an iPhone.")
            showPairing = true
            return nil
        }
        return code
    }

    private func pair(code: PairingCode) async {
        showPairing = true
        pairing = .working("Looking for \(code.name)…")
        let phoneKey = Curve25519.KeyAgreement.PrivateKey()
        let macKey: Curve25519.KeyAgreement.PublicKey
        do {
            macKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: code.macKey)
        } catch {
            pairing = .failed("The code's key is damaged. Show a new code on the Mac.")
            return
        }
        let connection = MacConnection(phoneKey: phoneKey, macKey: macKey, hello: MacSession.hello())
        let welcome: Link.Welcome
        do {
            welcome = try await MacFinder.connect(connection, macID: code.macID, hints: code.lan, relay: code.relay,
                                                  pairingSecret: code.secret, resume: false)
        } catch SecureChannel.Failure.notAuthorized {
            pairing = .failed("The Mac didn't accept this code. It may have expired or been used: show a new one.")
            return
        } catch {
            pairing = .failed("Couldn't reach \(code.name): \(MacConnection.describe(error)). "
                              + (code.relay == nil ? "The iPhone and the Mac need to be on the same network."
                                                   : "Check that the Mac is online and try again."))
            return
        }

        var mac = PairedMac(code: code)
        // The Mac's own word on its relay, over the authenticated channel.
        mac.relay = welcome.relay.flatMap { Relay.accepts($0) ? $0 : nil }
        do {
            try MacStore.storePhoneKey(phoneKey, for: mac.id)
            var macs = MacStore.load().filter { $0.id != mac.id }
            macs.append(mac)
            try MacStore.save(macs)
        } catch {
            connection.disconnect()
            pairing = .failed(error.localizedDescription)
            return
        }
        if let old = sessions.firstIndex(where: { $0.id == mac.id }) {
            sessions[old].stop()
            sessions.remove(at: old)
        }
        let session = MacSession(mac: mac, connection: connection)
        sessions.append(session)
        if active { session.start() }
        pairing = .paired(mac.name)
    }

    /// Forget a Mac on this phone. (The Mac still lists the phone until it
    /// is unpaired there; without the key the phone can't connect anyway.)
    func forget(_ session: MacSession) {
        session.stop()
        sessions.removeAll { $0.id == session.id }
        MacStore.deletePhoneKey(for: session.id)
        try? MacStore.save(MacStore.load().filter { $0.id != session.id })
    }
}
