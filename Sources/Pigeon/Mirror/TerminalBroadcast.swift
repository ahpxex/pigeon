import Foundation

/// Fans one tab's kernel change feed out to every viewer mirroring it.
///
/// Each viewer gets its own bounded queue and its own snapshot: a new
/// viewer waits for a snapshot cut just for it (viewers already in sync
/// skip it), a viewer that falls more than `queueBudget` behind is dropped
/// back to "needs a snapshot" instead of ever slowing the terminal, and a
/// `resync` from the kernel puts every viewer back there. So a viewer's
/// frames are always: snapshot, then exactly the events after it.
///
/// The feed only runs while someone subscribes.
final class TerminalBroadcast: @unchecked Sendable {
    enum Frame: Equatable {
        case snapshot(Data)
        case output(Data)
        case resize(Ghostty.SurfaceMirror.Resize)
        /// The tab closed. Last frame.
        case closed
    }

    final class Subscription: @unchecked Sendable {
        /// Strong: a viewer must still receive `closed` after the tab (which
        /// owns the broadcast) is gone. Released when the viewer cancels.
        fileprivate var broadcast: TerminalBroadcast?
        fileprivate var awaitingSnapshot = true
        fileprivate var frames: [Frame] = []
        fileprivate var queuedBytes = 0
        fileprivate var finished = false
        /// Called when frames are waiting. Runs wherever the frame came
        /// from (often the kernel's thread with the terminal locked), so
        /// it must only schedule work, e.g. `queue.async { drain… }`.
        fileprivate let wake: @Sendable () -> Void

        fileprivate init(wake: @escaping @Sendable () -> Void) { self.wake = wake }

        /// Everything queued since the last call, in order.
        func drain() -> [Frame] {
            guard let broadcast else { return [] }
            return broadcast.drain(self)
        }

        /// Stop receiving; the feed stops when the last viewer leaves.
        func cancel() {
            broadcast?.remove(self)
            broadcast = nil
        }

        /// Ask for a fresh snapshot (the viewer lost its state).
        func resync() { broadcast?.resync(self) }
    }

    static let queueBudget = 8 << 20

    private weak var surfaceView: Ghostty.SurfaceView?
    private let lock = NSLock()
    private var subscriptions: [Subscription] = []
    private var mirror: Ghostty.SurfaceMirror?
    private var closed = false
    private let snapshotQueue = DispatchQueue(label: "pigeon.mirror.snapshot", qos: .userInitiated)
    private var snapshotScheduled = false

    init(surfaceView: Ghostty.SurfaceView) {
        self.surfaceView = surfaceView
    }

    /// Start mirroring for one viewer. Main thread (starting the feed
    /// touches the surface). Nil when the tab is already gone.
    @MainActor
    func subscribe(wake: @escaping @Sendable () -> Void) -> Subscription? {
        let subscription = Subscription(wake: wake)
        subscription.broadcast = self
        lock.lock()
        if closed { lock.unlock(); return nil }
        subscriptions.append(subscription)
        let needsFeed = mirror == nil
        lock.unlock()
        if needsFeed {
            guard let started = surfaceView?.startMirror(handler: { [weak self] event in
                self?.handle(event)
            }) else {
                remove(subscription)
                return nil
            }
            lock.lock()
            mirror = started
            lock.unlock()
        }
        scheduleSnapshot()
        return subscription
    }

    // MARK: - Kernel events (kernel thread, terminal locked)

    private func handle(_ event: Ghostty.SurfaceMirror.Event) {
        var woken: [Subscription] = []
        var needSnapshot = false
        lock.lock()
        switch event {
        case .output(let bytes):
            for sub in subscriptions where !sub.awaitingSnapshot {
                if case .output(let previous)? = sub.frames.last {
                    sub.frames[sub.frames.count - 1] = .output(previous + bytes)
                } else {
                    sub.frames.append(.output(bytes))
                }
                sub.queuedBytes += bytes.count
                if sub.queuedBytes > Self.queueBudget {
                    // Fell too far behind: a snapshot is cheaper than the
                    // backlog, and the terminal never waits for a viewer.
                    sub.frames = []
                    sub.queuedBytes = 0
                    sub.awaitingSnapshot = true
                    needSnapshot = true
                } else {
                    woken.append(sub)
                }
            }
        case .resize(let size):
            for sub in subscriptions where !sub.awaitingSnapshot {
                sub.frames.append(.resize(size))
                woken.append(sub)
            }
        case .resync:
            for sub in subscriptions {
                sub.frames = []
                sub.queuedBytes = 0
                sub.awaitingSnapshot = true
            }
            needSnapshot = !subscriptions.isEmpty
        case .snapshot(let bytes):
            for sub in subscriptions where sub.awaitingSnapshot {
                sub.frames = [.snapshot(bytes)]
                sub.queuedBytes = bytes.count
                sub.awaitingSnapshot = false
                woken.append(sub)
            }
        case .closed:
            closed = true
            mirror = nil
            for sub in subscriptions {
                sub.frames.append(.closed)
                sub.finished = true
                woken.append(sub)
            }
        }
        lock.unlock()
        for sub in woken { sub.wake() }
        // Never snapshot from here: the kernel holds the terminal lock.
        if needSnapshot { scheduleSnapshot() }
    }

    // MARK: - Snapshots

    private func scheduleSnapshot(after delay: TimeInterval = 0) {
        lock.lock()
        if snapshotScheduled || closed { lock.unlock(); return }
        snapshotScheduled = true
        lock.unlock()
        snapshotQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.takeSnapshot(attempt: 0)
        }
    }

    private func takeSnapshot(attempt: Int) {
        lock.lock()
        let mirror = self.mirror
        let wanted = subscriptions.contains { $0.awaitingSnapshot }
        lock.unlock()
        guard let mirror, wanted else {
            lock.lock(); snapshotScheduled = false; lock.unlock()
            return
        }
        switch mirror.snapshot() {
        case .delivered:
            // A viewer that fell behind after this snapshot's cut point
            // still needs one of its own.
            lock.lock()
            snapshotScheduled = false
            let stillWanted = self.mirror != nil && subscriptions.contains { $0.awaitingSnapshot }
            lock.unlock()
            if stillWanted { scheduleSnapshot(after: 0.05) }
        case .retryLater, .unavailable:
            // retryLater: an unfinished sequence too long to keep is still
            // arriving; it ends soon. unavailable: encoding failed (out of
            // memory) or the surface is going away, in which case `closed`
            // follows and the next attempt finds no mirror. Back off to
            // half a second, then two seconds, never spinning.
            let delay = min(2, 0.02 * pow(2, Double(min(attempt, 7))))
            snapshotQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.takeSnapshot(attempt: attempt + 1)
            }
        }
    }

    // MARK: - Viewers

    fileprivate func drain(_ sub: Subscription) -> [Frame] {
        lock.lock()
        defer { lock.unlock() }
        let frames = sub.frames
        sub.frames = []
        sub.queuedBytes = 0
        return frames
    }

    fileprivate func resync(_ sub: Subscription) {
        lock.lock()
        sub.frames = []
        sub.queuedBytes = 0
        sub.awaitingSnapshot = true
        lock.unlock()
        scheduleSnapshot()
    }

    fileprivate func remove(_ sub: Subscription) {
        lock.lock()
        subscriptions.removeAll { $0 === sub }
        let stop = subscriptions.isEmpty ? mirror : nil
        if stop != nil { mirror = nil }
        lock.unlock()
        // Clearing the kernel callback takes the terminal lock; never
        // called from the kernel thread (viewers cancel from their own).
        stop?.stop()
    }
}
