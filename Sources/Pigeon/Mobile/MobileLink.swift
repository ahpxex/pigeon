import Foundation
import PigeonLink
import os

/// One paired phone's side of the link: the terminals it mirrors
/// (streams), what it has been sent and has acknowledged, and its current
/// connection, if any.
///
/// Streams outlive a connection by `gracePeriod`: a phone that drops off
/// Wi-Fi for a moment reconnects, says which frame it applied last
/// (`Hello.resume`), and continues from there instead of downloading the
/// scrollback again. Meanwhile each stream's subscription keeps queueing;
/// a phone gone long enough to fall `TerminalBroadcast.queueBudget`
/// behind gets a snapshot instead of the backlog, as a slow one would.
///
/// Flow control: at most `window` bytes of frames are in flight per
/// stream (sent, not yet acknowledged). Past that the stream stops
/// draining its subscription, so a phone on a slow link makes the
/// broadcast drop it back to a snapshot rather than piling frames up
/// here: the terminal never waits for a phone.
///
/// Threads: the receive loop and the send loop run as tasks; the
/// subscription's wake comes from the kernel's thread, with the terminal
/// locked. All state is under `lock`, which is never held while calling
/// the kernel or awaiting. The wake path takes only `wakeLock` (held for
/// a pointer read), so a busy `lock` can never stall the terminal.
final class MobileLink: @unchecked Sendable {
    static let window = 1 << 20
    static let maxStreams = 32
    static let gracePeriod: TimeInterval = 120
    /// Output is cut into frames of at most this size so acknowledgements
    /// (and the window) move smoothly through a flood.
    static let outputChunk = 128 << 10

    private static let log = Logger(subsystem: "dev.ahpx.pigeon", category: "mobile")

    let deviceID: String
    private(set) var deviceName: String

    private let lock = NSLock()
    private var streams: [UInt32: Stream] = [:]
    private var connection: Connection? {
        didSet {
            wakeLock.lock()
            wakeTarget = connection?.continuation
            wakeLock.unlock()
        }
    }
    private let wakeLock = NSLock()
    private var wakeTarget: AsyncStream<Void>.Continuation?
    private var grace: DispatchWorkItem?

    /// Runs on the main queue when the grace period ends with no phone
    /// connected: the owner forgets this link.
    var onExpired: (@MainActor (MobileLink) -> Void)?

    init(deviceID: String, deviceName: String) {
        self.deviceID = deviceID
        self.deviceName = deviceName
    }

    private final class Stream {
        let id: UInt32
        let tab: UUID
        var subscription: TerminalBroadcast.Subscription?
        var nextSeq: UInt64 = 1
        /// Seq-ordered. `entries[..<sentCount]` are sent and not yet
        /// acknowledged; the rest are drained but not sent.
        var entries: [Entry] = []
        var sentCount = 0
        var inflight = 0
        /// `closed` has been drained: nothing follows it.
        var finished = false

        init(id: UInt32, tab: UUID, subscription: TerminalBroadcast.Subscription) {
            self.id = id
            self.tab = tab
            self.subscription = subscription
        }

        var hasUnsent: Bool { sentCount < entries.count }
    }

    private struct Entry {
        let seq: UInt64
        let frame: Link.TerminalFrame
        let bytes: Int
    }

    final class Connection: @unchecked Sendable {
        /// Names this connection's agent-session watches (MobileAgentFeed).
        let id = UUID()
        let channel: SecureChannel
        fileprivate let signal: AsyncStream<Void>
        fileprivate let continuation: AsyncStream<Void>.Continuation
        // Guarded by the link's lock.
        fileprivate var controls: [Link.Control] = []
        fileprivate var ready = false

        init(channel: SecureChannel) {
            self.channel = channel
            // Wakes coalesce: one pending signal is as good as a hundred.
            (signal, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        }
    }

    // MARK: - Connections

    /// Which of the phone's streams can continue: the stream still exists
    /// for the same tab, and every frame after `lastSeq` is still held.
    func resumable(_ requests: [Link.Hello.Resume]) -> [UInt32] {
        lock.lock()
        defer { lock.unlock() }
        return requests.compactMap { request in
            guard let stream = streams[request.stream],
                  stream.tab.uuidString == request.tab,
                  request.lastSeq < stream.nextSeq,
                  (stream.entries.first?.seq ?? stream.nextSeq) <= request.lastSeq + 1
            else { return nil }
            return request.stream
        }
    }

    /// Take over with a new connection. Streams in `resumed` rewind to
    /// just after the phone's `lastSeq`; every other stream ends. The
    /// previous connection, if any, is closed.
    func connect(_ channel: SecureChannel, hello: Link.Hello, resumed: [UInt32]) -> Connection {
        let connection = Connection(channel: channel)
        let lastSeqs = Dictionary(hello.resume.map { ($0.stream, $0.lastSeq) }, uniquingKeysWith: { $1 })
        var dropped: [TerminalBroadcast.Subscription] = []
        lock.lock()
        deviceName = hello.device
        grace?.cancel()
        grace = nil
        let previous = self.connection
        for (id, stream) in streams {
            if resumed.contains(id), let lastSeq = lastSeqs[id] {
                stream.entries.removeAll { $0.seq <= lastSeq }
                stream.sentCount = 0
                stream.inflight = 0
            } else {
                if let subscription = stream.subscription { dropped.append(subscription) }
                streams.removeValue(forKey: id)
            }
        }
        // Promised in the welcome but gone since (closed and acknowledged
        // through the old connection in the meantime).
        for id in resumed where streams[id] == nil {
            connection.controls.append(.detached(stream: id, reason: "the tab closed"))
        }
        self.connection = connection
        lock.unlock()
        dropped.forEach { $0.cancel() }
        if let previous { close(previous) }
        return connection
    }

    /// Serve a connection until it ends. `first` is a message already
    /// read (a pairing's proof) to handle before reading more.
    func run(_ connection: Connection, first: Link.Message? = nil) async {
        let sender = Task { await sendLoop(connection) }
        defer {
            sender.cancel()
            ended(connection)
            let id = connection.id
            Task { @MainActor in MobileAgentFeed.shared.unwatchAll(by: id) }
        }
        do {
            if let first, !(await handle(first, on: connection)) { return }
            while true {
                let message = try await connection.channel.receive()
                guard await handle(message, on: connection) else { return }
            }
        } catch {
            Self.log.info("phone \(self.deviceName, privacy: .public) disconnected: \(String(describing: error), privacy: .public)")
        }
    }

    /// Close everything now (the phone was unpaired, or the service is
    /// stopping): no grace period.
    func terminate() {
        lock.lock()
        let connection = self.connection
        self.connection = nil
        grace?.cancel()
        grace = nil
        let subscriptions = streams.values.compactMap(\.subscription)
        streams.removeAll()
        lock.unlock()
        subscriptions.forEach { $0.cancel() }
        if let connection { close(connection) }
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connection != nil
    }

    private func ended(_ connection: Connection) {
        lock.lock()
        guard connection === self.connection else {
            lock.unlock()
            close(connection)
            return
        }
        self.connection = nil
        let item = DispatchWorkItem { [weak self] in self?.expire() }
        grace = item
        lock.unlock()
        close(connection)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.gracePeriod, execute: item)
    }

    private func expire() {
        lock.lock()
        guard connection == nil else { lock.unlock(); return }
        grace = nil
        let subscriptions = streams.values.compactMap(\.subscription)
        streams.removeAll()
        lock.unlock()
        subscriptions.forEach { $0.cancel() }
        Task { @MainActor in self.onExpired?(self) }
    }

    private func close(_ connection: Connection) {
        connection.continuation.finish()
        connection.channel.close()
    }

    // MARK: - Tab list

    /// Queue the tab list for the phone (once it said it's ready); a list
    /// not sent yet is replaced, never queued twice.
    func pushTabs(_ tabs: [Link.TabInfo]) {
        lock.lock()
        guard let connection, connection.ready else { lock.unlock(); return }
        connection.controls.removeAll { if case .tabs = $0 { return true } else { return false } }
        connection.controls.append(.tabs(tabs))
        lock.unlock()
        connection.continuation.yield()
    }

    /// Run with `lock` held. Synchronous, so usable from async code
    /// without holding the lock across a suspension.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func reply(_ control: Link.Control, on connection: Connection) {
        lock.lock()
        connection.controls.append(control)
        lock.unlock()
        connection.continuation.yield()
    }

    /// Queue a control for `connection` if it is still this phone's
    /// connection; false once it was replaced or ended.
    private func push(_ control: Link.Control, on connection: Connection) -> Bool {
        lock.lock()
        guard connection === self.connection else {
            lock.unlock()
            return false
        }
        connection.controls.append(control)
        lock.unlock()
        connection.continuation.yield()
        return true
    }

    // MARK: - Sending

    /// Something may be ready to send. Called from the kernel's thread
    /// (with the terminal locked): only signals.
    private func wake() {
        wakeLock.lock()
        let continuation = wakeTarget
        wakeLock.unlock()
        continuation?.yield()
    }

    private func sendLoop(_ connection: Connection) async {
        for await _ in connection.signal {
            while let batch = nextBatch(for: connection) {
                for message in batch {
                    do {
                        try await connection.channel.send(message)
                    } catch {
                        connection.channel.close()
                        return
                    }
                }
            }
        }
    }

    /// The next messages to send: pending controls, then frames from each
    /// stream in turn while its window has room. Nil when there's nothing
    /// (or this connection was replaced).
    private func nextBatch(for connection: Connection) -> [Link.Message]? {
        var batch: [Link.Message] = []
        var finishedSubscriptions: [TerminalBroadcast.Subscription] = []
        lock.lock()
        guard connection === self.connection else { lock.unlock(); return nil }
        batch = connection.controls.map(Link.Message.control)
        connection.controls.removeAll()
        var batchBytes = 0
        var progress = true
        let ordered = streams.values.sorted { $0.id < $1.id }
        while progress && batchBytes < Self.window {
            progress = false
            for stream in ordered where stream.inflight < Self.window {
                if !stream.hasUnsent, !stream.finished, let subscription = stream.subscription {
                    fill(stream, from: subscription)
                    if stream.finished {
                        finishedSubscriptions.append(subscription)
                        stream.subscription = nil
                    }
                }
                guard stream.hasUnsent else { continue }
                let entry = stream.entries[stream.sentCount]
                stream.sentCount += 1
                stream.inflight += entry.bytes
                batchBytes += entry.bytes
                batch.append(.frame(Link.StreamFrame(stream: stream.id, seq: entry.seq, frame: entry.frame)))
                progress = true
            }
        }
        lock.unlock()
        finishedSubscriptions.forEach { $0.cancel() }
        return batch.isEmpty ? nil : batch
    }

    /// Move a subscription's queued frames into the stream, numbered.
    /// Lock held.
    private func fill(_ stream: Stream, from subscription: TerminalBroadcast.Subscription) {
        func add(_ frame: Link.TerminalFrame, bytes: Int) {
            stream.entries.append(Entry(seq: stream.nextSeq, frame: frame, bytes: bytes + 16))
            stream.nextSeq += 1
        }
        for frame in subscription.drain() {
            switch frame {
            case .snapshot(let data):
                add(.snapshot(data), bytes: data.count)
            case .output(let data):
                var offset = data.startIndex
                while offset < data.endIndex {
                    let end = data.index(offset, offsetBy: Self.outputChunk, limitedBy: data.endIndex) ?? data.endIndex
                    add(.output(data[offset..<end]), bytes: end - offset)
                    offset = end
                }
            case .resize(let size):
                add(.resize(cols: size.cols, rows: size.rows, cellWidth: size.cellWidth, cellHeight: size.cellHeight), bytes: 12)
            case .closed:
                add(.closed, bytes: 0)
                stream.finished = true
            }
        }
    }

    // MARK: - Receiving

    /// Handle one message from the phone; false ends the connection.
    private func handle(_ message: Link.Message, on connection: Connection) async -> Bool {
        guard case .control(let control) = message else {
            Self.log.error("phone sent a terminal frame; closing")
            return false
        }
        switch control {
        case .ready:
            let tabs = await MainActor.run { MobileTabFeed.shared.tabs }
            locked { connection.ready = true }
            pushTabs(tabs)
            // Resumed streams have frames to (re)send.
            connection.continuation.yield()
        case .attach(let id, let tab):
            await attach(stream: id, tab: tab, on: connection)
        case .detach(let id):
            locked { streams.removeValue(forKey: id)?.subscription }?.cancel()
        case .ack(let id, let seq):
            acknowledge(stream: id, through: seq)
            connection.continuation.yield()
        case .resync(let id):
            locked {
                // A finished stream has nothing to resync, and its unsent
                // frames include `closed`.
                guard let stream = streams[id], !stream.finished else { return }
                // Frames not sent yet precede the coming snapshot: useless.
                // Their numbers are reused, so the phone sees no gap.
                if stream.hasUnsent {
                    stream.nextSeq = stream.entries[stream.sentCount].seq
                    stream.entries.removeSubrange(stream.sentCount...)
                }
                stream.subscription?.resync()
            }
        case .text(let tab, let text):
            await input(tab: tab, on: connection) { $0.typeRemoteText(text) }
        case .paste(let tab, let text):
            await input(tab: tab, on: connection) { view in
                if let problem = view.pasteRemoteText(text) { self.reply(.error(problem), on: connection) }
            }
        case .key(let tab, let key):
            if key.mods.contains(.cmd) {
                reply(.error("⌘ shortcuts aren't sent to the Mac"), on: connection)
                return true
            }
            let remote = Ghostty.SurfaceView.RemoteKey(
                name: key.key, shift: key.mods.contains(.shift),
                ctrl: key.mods.contains(.ctrl), alt: key.mods.contains(.alt))
            await input(tab: tab, on: connection) { view in
                if !view.pressRemoteKey(remote) {
                    self.reply(.error("unknown key \(key.key)"), on: connection)
                }
            }
        case .select(let tab):
            await MainActor.run {
                guard let (manager, tab) = MobileTabFeed.owner(of: tab) else { return }
                manager.select(tab)
            }
        case .watch(let tab):
            let id = connection.id
            await MainActor.run {
                MobileAgentFeed.shared.watch(tab: tab, by: id) { [weak self, weak connection] update in
                    guard let self, let connection else { return false }
                    return self.push(.agent(update), on: connection)
                }
            }
        case .unwatch(let tab):
            let id = connection.id
            await MainActor.run { MobileAgentFeed.shared.unwatch(tab: tab, by: id) }
        case .act(let id, let action):
            // Not awaited here: a send waits for the agent to take the
            // paste in, and the receive loop (acknowledgements) must not.
            Task { @MainActor in
                let error = await MobileAgentFeed.perform(action)
                self.reply(.acted(id: id, error: error), on: connection)
            }
        case .tabs, .detached, .error, .agent, .acted:
            Self.log.error("phone sent a Mac-side control; closing")
            return false
        }
        return true
    }

    private func attach(stream id: UInt32, tab: String, on connection: Connection) async {
        let (previous, full) = locked {
            (streams.removeValue(forKey: id), streams.count >= Self.maxStreams)
        }
        previous?.subscription?.cancel()
        if full {
            reply(.detached(stream: id, reason: "too many terminals open on this phone"), on: connection)
            return
        }
        let subscription: TerminalBroadcast.Subscription? = await MainActor.run {
            guard let (_, terminal) = MobileTabFeed.owner(of: tab) else { return nil }
            return terminal.broadcast.subscribe { [weak self] in self?.wake() }
        }
        guard let subscription, let uuid = UUID(uuidString: tab) else {
            reply(.detached(stream: id, reason: "the tab doesn't exist"), on: connection)
            return
        }
        locked { streams[id] = Stream(id: id, tab: uuid, subscription: subscription) }
        // The snapshot may have arrived (and woken nobody) before the
        // stream was registered.
        wake()
    }

    private func acknowledge(stream id: UInt32, through seq: UInt64) {
        var finished: TerminalBroadcast.Subscription?
        lock.lock()
        if let stream = streams[id] {
            // Only sent frames can be acknowledged.
            var count = 0
            while count < stream.sentCount && stream.entries[count].seq <= seq {
                stream.inflight -= stream.entries[count].bytes
                count += 1
            }
            stream.entries.removeFirst(count)
            stream.sentCount -= count
            if stream.finished && stream.entries.isEmpty {
                finished = stream.subscription
                streams.removeValue(forKey: id)
            }
        }
        lock.unlock()
        finished?.cancel()
    }

    private func input(tab: String, on connection: Connection,
                       _ body: @escaping @MainActor (Ghostty.SurfaceView) -> Void) async {
        let found = await MainActor.run { () -> Bool in
            guard let (_, terminal) = MobileTabFeed.owner(of: tab) else { return false }
            body(terminal.surfaceView)
            return true
        }
        if !found { reply(.error("the tab doesn't exist"), on: connection) }
    }
}
