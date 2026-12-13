import CryptoKit
import Foundation
import PigeonLink
import PigeonPhone
import PigeonReplica
import UIKit

/// Streams with frames not drawn yet. The connection marks them from its
/// receive task; a terminal view's display link takes them. Thread-safe.
final class FrameSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var dirty: Set<UInt32> = []

    func mark(_ stream: UInt32) {
        lock.lock(); dirty.insert(stream); lock.unlock()
    }

    func take(_ stream: UInt32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return dirty.remove(stream) != nil
    }
}

/// One paired Mac as the UI sees it: connection status, its tabs, and the
/// tabs this phone is mirroring. Keeps the connection up while the app is
/// active (reconnecting with backoff, resuming streams), drops it when
/// the app goes to the background, and stops trying when the Mac refuses.
@MainActor
final class MacSession: ObservableObject, Identifiable {
    enum Status: Equatable {
        case idle
        case connecting
        case connected
        /// Lost or unreachable; retrying.
        case retrying(String)
        /// The Mac said no (versions differ, unpaired): retrying won't help.
        case refused(String)
    }

    nonisolated let id: String
    @Published private(set) var mac: PairedMac
    @Published private(set) var status: Status = .idle
    @Published private(set) var tabs: [Link.TabInfo] = []
    /// The latest error the Mac reported (a refused paste, …), shown
    /// briefly by the terminal screen.
    @Published var notice: String?

    let connection: MacConnection
    let frames = FrameSignal()
    private var streamForTab: [String: UInt32] = [:]
    private var wantConnected = false
    private var connectTask: Task<Void, Never>?
    private var failures = 0

    static func hello() -> Link.Hello {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return Link.Hello(app: "Pigeon \(version) (iOS)", device: UIDevice.current.name,
                          ghostty: ReplicaTerminal.kernelVersion, snapshotFormat: 1)
    }

    /// `connection` already connected (pairing just did) or not yet.
    init(mac: PairedMac, connection: MacConnection) {
        self.id = mac.id
        self.mac = mac
        self.connection = connection
        connection.onEvent = { [weak self, frames] event in
            if case .frames(let stream) = event {
                frames.mark(stream)
                return
            }
            Task { @MainActor in self?.handle(event) }
        }
        if connection.isConnected {
            status = .connected
            tabs = connection.tabs
        }
    }

    // MARK: Connecting

    /// Keep connected (the app became active).
    func start() {
        wantConnected = true
        if case .refused = status { return }
        guard !connection.isConnected, connectTask == nil else { return }
        connectTask = Task { await connectLoop() }
    }

    /// Let go (the app went to the background). Streams stay, to resume.
    func stop() {
        wantConnected = false
        connectTask?.cancel()
        connectTask = nil
        connection.disconnect()
        status = .idle
    }

    /// Try again after a refusal (the user updated the Mac, say).
    func retry() {
        status = .idle
        failures = 0
        start()
    }

    private func connectLoop() async {
        defer { connectTask = nil }
        while wantConnected && !Task.isCancelled && !connection.isConnected {
            status = failures == 0 ? .connecting : status
            do {
                _ = try await MacFinder.connect(connection, macID: mac.id, hints: mac.lan,
                                                resume: !connection.streamIDs.isEmpty)
                failures = 0
                status = .connected
                tabs = connection.tabs
                return
            } catch SecureChannel.Failure.refused(let reason) {
                status = .refused(reason)
                return
            } catch {
                failures += 1
                status = .retrying(MacConnection.describe(error))
                let delay = [1.0, 2.0, 4.0, 8.0, 15.0][min(failures - 1, 4)]
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func handle(_ event: MacConnection.Event) {
        switch event {
        case .connected:
            status = .connected
        case .tabs(let list):
            tabs = list
        case .error(let text):
            notice = text
        case .detached(let stream, _):
            streamForTab = streamForTab.filter { $0.value != stream }
        case .disconnected(let reason):
            guard reason != nil, wantConnected else { return }
            status = .retrying(reason ?? "")
            if connectTask == nil { connectTask = Task { await connectLoop() } }
        case .frames:
            break
        }
    }

    // MARK: Tabs

    /// The stream mirroring `tab`, attaching it first if needed.
    func stream(for tab: String) async -> UInt32? {
        if let id = streamForTab[tab], connection.streamIDs.contains(id) { return id }
        do {
            let id = try await connection.attach(tab: tab)
            streamForTab[tab] = id
            return id
        } catch {
            notice = MacConnection.describe(error)
            return nil
        }
    }

    /// Stop mirroring `tab` (the screen showing it went away).
    func release(tab: String) {
        guard let id = streamForTab.removeValue(forKey: tab) else { return }
        Task { try? await connection.detach(stream: id) }
    }

    func send(_ control: Link.Control) {
        Task {
            do { try await connection.send(control) } catch { notice = MacConnection.describe(error) }
        }
    }
}
