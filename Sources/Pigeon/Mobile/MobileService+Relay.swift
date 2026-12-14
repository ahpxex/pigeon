import AppKit
import Foundation
import Network
import PigeonLink

/// The relay (Settings → iPhone): how a paired phone reaches this Mac
/// when they aren't on one network. The Mac holds a seat in its room
/// (`RelaySeat`) while the phone link is on and a phone is paired or a
/// pairing code is showing; every phone arriving through it is handed to
/// `handle(_:)`, the same handshake and admission as a LAN connection.
/// The relay passes Noise records only.
extension MobileService {
    private static let relayEnabledKey = "mobileRelayEnabled"
    private static let relayAddressKey = "mobileRelayURL"

    /// Settings: use a relay at all. On unless turned off — except in the
    /// dev build, which runs tests and experiments and shouldn't sit in
    /// the real relay unless asked to.
    var relayEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.relayEnabledKey) as? Bool ?? !AppVariant.isDev }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.relayEnabledKey)
            objectWillChange.send()
            updateRelay()
        }
    }

    /// Settings: the relay's address as typed; empty means Pigeon's own.
    var relayAddress: String {
        UserDefaults.standard.string(forKey: Self.relayAddressKey) ?? ""
    }

    /// Store a relay address; refused (false) unless it's one Pigeon uses
    /// (`Relay.accepts`). Empty goes back to Pigeon's own relay.
    @discardableResult
    func setRelayAddress(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || URL(string: trimmed).map(Relay.accepts) == true else { return false }
        UserDefaults.standard.set(trimmed, forKey: Self.relayAddressKey)
        objectWillChange.send()
        updateRelay()
        return true
    }

    /// Tests point the relay at one they run (or turn it off) without
    /// touching the user's setting; in memory only (driver
    /// `/mobile/relay`). `.some(nil)` = no relay.
    static var relayOverride: URL??

    /// Tests make phones use the relay by refusing them on the LAN
    /// (driver `/mobile/relay {refuseLAN}`); in memory only.
    static var refuseLAN = false

    /// The relay this Mac uses and tells phones about; nil for none.
    var relayURL: URL? {
        if let override = Self.relayOverride { return override }
        guard relayEnabled else { return nil }
        let typed = relayAddress
        return typed.isEmpty ? Relay.defaultURL : URL(string: typed).flatMap { Relay.accepts($0) ? $0 : nil }
    }

    /// Take, keep, move or leave the seat to match the settings, the
    /// switch and whether any phone could come through it.
    func updateRelay() {
        let wanted = isEnabled && (!devices.isEmpty || pairing != nil) ? relayURL : nil
        guard let wanted, let macKey else {
            leaveRelay()
            return
        }
        if relaySeat?.base == wanted { return }
        leaveRelay()
        watchForBetterTimes()
        // Which seat a callback is from, without the seat's callbacks
        // holding the seat.
        let token = UUID()
        let seat = RelaySeat(base: wanted, macKey: macKey) { [weak self] transport in
            Task { @MainActor in
                // A session from a seat since given up is closed with it.
                guard let self, self.relayToken == token else { return transport.close() }
                self.handle(transport)
            }
        } onState: { [weak self] state in
            Task { @MainActor in
                guard let self, self.relayToken == token else { return }
                self.relayState = state
            }
        }
        relaySeat = seat
        relayToken = token
        relayState = .connecting
        seat.start()
    }

    private func leaveRelay() {
        relaySeat?.stop()
        relaySeat = nil
        relayToken = nil
        relayState = nil
        for watcher in relayWatchers {
            if let monitor = watcher as? NWPathMonitor { monitor.cancel() }
            else { NSWorkspace.shared.notificationCenter.removeObserver(watcher) }
        }
        relayWatchers.removeAll()
    }

    /// A seat waiting to reconnect tries again when the network changes or
    /// the Mac wakes, instead of sitting out its backoff.
    private func watchForBetterTimes() {
        guard relayWatchers.isEmpty else { return }
        let wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.relaySeat?.retryNow() }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.relaySeat?.retryNow() }
        }
        monitor.start(queue: DispatchQueue(label: "pigeon.mobile.relay.path"))
        relayWatchers = [wake, monitor]
    }
}
