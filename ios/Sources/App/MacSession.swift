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
    /// How the connection reaches the Mac while connected.
    @Published private(set) var route: MacConnection.Route?
    @Published private(set) var tabs: [Link.TabInfo] = []
    /// Watched tabs' agent sessions (AgentChatModel).
    @Published private(set) var agentViews: [String: Link.Agent.View] = [:]
    private var agentWatchers: [String: Int] = [:]
    /// Watch and unwatch go out in the order they were asked for: two
    /// independent sends could overtake each other, and an unwatch landing
    /// after the watch that replaced it would leave the tab unwatched.
    private var watchChain: Task<Void, Never>?
    /// The latest error the Mac reported (a refused paste, …), shown
    /// briefly by the terminal screen.
    @Published var notice: String?

    let connection: MacConnection
    let frames = FrameSignal()
    /// Typing, keys and pastes go out one after another, in the order
    /// they were made: a task per message could overtake the one before
    /// (a key pressed right after text arriving first).
    private nonisolated let outbox: AsyncStream<Link.Control>.Continuation
    private var streamForTab: [String: UInt32] = [:]
    private var wantConnected = false
    private var connectTask: Task<Void, Never>?
    private var failures = 0
    /// Tasks waiting for the connection to come up (see untilConnected).
    private var connectedWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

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
        let (controls, outbox) = AsyncStream.makeStream(of: Link.Control.self)
        self.outbox = outbox
        Task { [weak self] in
            for await control in controls {
                do {
                    try await connection.send(control)
                } catch {
                    self?.notice = MacConnection.describe(error)
                }
            }
        }
        connection.onEvent = { [weak self, frames] event in
            if case .frames(let stream) = event {
                frames.mark(stream)
                return
            }
            Task { @MainActor in self?.handle(event) }
        }
        if connection.isConnected {
            status = .connected
            route = connection.route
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
                let welcome = try await MacFinder.connect(connection, macID: mac.id, hints: mac.lan, relay: mac.relay,
                                                          resume: !connection.streamIDs.isEmpty)
                learn(welcome)
                failures = 0
                status = .connected
                route = connection.route
                tabs = connection.tabs
                connectionIsUp()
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

    /// The Mac says which relay it's reachable through (or that it has
    /// none): remembered, so the phone finds it there when away.
    private func learn(_ welcome: Link.Welcome) {
        let relay = welcome.relay.flatMap { Relay.accepts($0) ? $0 : nil }
        guard relay != mac.relay else { return }
        mac.relay = relay
        var macs = MacStore.load()
        guard let index = macs.firstIndex(where: { $0.id == mac.id }) else { return }
        macs[index].relay = relay
        try? MacStore.save(macs)
    }

    private func handle(_ event: MacConnection.Event) {
        switch event {
        case .connected:
            status = .connected
            route = connection.route
            connectionIsUp()
        case .tabs(let list):
            tabs = list
        case .error(let text):
            notice = text
        case .detached(let stream, _):
            streamForTab = streamForTab.filter { $0.value != stream }
        case .disconnected(let reason):
            route = nil
            guard reason != nil, wantConnected else { return }
            status = .retrying(reason ?? "")
            if connectTask == nil { connectTask = Task { await connectLoop() } }
        case .agent(let tab):
            if let view = connection.agentView(tab: tab) { agentViews[tab] = view }
        case .frames:
            break
        }
    }

    // MARK: Tabs

    /// The stream mirroring `tab`, attaching it first if needed. Not
    /// connected yet (the app has just started, the link is coming back),
    /// it attaches once the connection is up: failing then would leave the
    /// terminal blank for good, while what is typed in it still reached
    /// the Mac. Nil when the Mac won't (the tab is gone), or when the
    /// asking task is cancelled (the view went away).
    func stream(for tab: String) async -> UInt32? {
        if let id = streamForTab[tab], connection.streamIDs.contains(id) { return id }
        while !Task.isCancelled {
            guard connection.isConnected else {
                await untilConnected()
                continue
            }
            do {
                let id = try await connection.attach(tab: tab)
                guard !Task.isCancelled else {
                    try? await connection.detach(stream: id)
                    return nil
                }
                streamForTab[tab] = id
                return id
            } catch {
                // The link dropped on the way: again once it is back.
                if !connection.isConnected { continue }
                notice = MacConnection.describe(error)
                return nil
            }
        }
        return nil
    }

    /// Returns once the connection is up, or the waiting task is cancelled.
    private func untilConnected() async {
        let key = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if connection.isConnected || Task.isCancelled {
                    continuation.resume()
                } else {
                    connectedWaiters[key] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.connectedWaiters.removeValue(forKey: key)?.resume() }
        }
    }

    private func connectionIsUp() {
        let waiters = connectedWaiters.values
        connectedWaiters = [:]
        for waiter in waiters { waiter.resume() }
    }

    /// Stop mirroring `tab` (the screen showing it went away).
    func release(tab: String) {
        guard let id = streamForTab.removeValue(forKey: tab) else { return }
        Task { try? await connection.detach(stream: id) }
    }

    // MARK: Agent sessions

    /// Follow a tab's agent session while any view shows it.
    func watchAgent(tab: String) {
        agentWatchers[tab, default: 0] += 1
        guard agentWatchers[tab] == 1 else { return }
        // Not connected: the watch is sent when the connection is up.
        chainWatch { try? await $0.watch(tab: tab) }
    }

    func unwatchAgent(tab: String) {
        guard let count = agentWatchers[tab] else { return }
        if count > 1 { agentWatchers[tab] = count - 1; return }
        agentWatchers.removeValue(forKey: tab)
        agentViews.removeValue(forKey: tab)
        chainWatch { try? await $0.unwatch(tab: tab) }
    }

    private func chainWatch(_ body: @escaping @Sendable (MacConnection) async -> Void) {
        let previous = watchChain
        let connection = connection
        watchChain = Task {
            await previous?.value
            await body(connection)
        }
    }

    /// Act on an agent session: nil when the Mac did it, else why not.
    func perform(_ action: Link.Agent.Action) async -> String? {
        do {
            return try await connection.perform(action)
        } catch {
            return MacConnection.describe(error)
        }
    }

    func send(_ control: Link.Control) {
        outbox.yield(control)
    }

    deinit {
        outbox.finish()
    }
}
