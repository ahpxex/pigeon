import Foundation
import os

/// Fans one tab's kernel change feed out to every viewer mirroring it.
///
/// Each viewer gets its own bounded queue and its own snapshot:
/// - a new viewer waits for a snapshot cut just for it (viewers already in
///   sync skip it);
/// - a viewer more than `queueBudget` behind is dropped back to "needs a
///   snapshot" instead of ever slowing the terminal, and if it keeps
///   falling behind its snapshots are spaced out (a slow phone under a
///   flood sees the screen jump ahead every few seconds instead of the
///   Mac encoding scrollback in a loop);
/// - a `resync` from the kernel puts every viewer back there.
/// So a viewer's frames are always: snapshot, then exactly the events after
/// it.
///
/// The kernel calls in with the terminal locked, so that path only appends
/// what it was given; merging and everything else happens on `drain`.
///
/// The feed runs while someone subscribes. Starting and stopping it happen
/// on the main thread, so a viewer that reconnects while its old
/// subscription is being cancelled never sees the feed half stopped.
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
        // All below guarded by the broadcast's lock.
        fileprivate var awaitingSnapshot = true
        fileprivate var frames: [Frame] = []
        fileprivate var queuedBytes = 0
        /// Consecutive times this viewer fell behind, and when it last did:
        /// spaces out its snapshots while it can't keep up.
        fileprivate var fellBehind = 0
        fileprivate var lastFellBehind: Date?
        /// Called when frames are waiting. Runs wherever the frame came
        /// from (often the kernel's thread with the terminal locked), so
        /// it must only schedule work, e.g. `queue.async { drain… }`.
        fileprivate let wake: @Sendable () -> Void

        fileprivate init(wake: @escaping @Sendable () -> Void) { self.wake = wake }

        /// Everything queued since the last call, in order; consecutive
        /// output merged.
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
    private static let log = Logger(subsystem: "dev.ahpx.pigeon", category: "mirror")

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

    /// Start mirroring for one viewer. Nil when the tab is already gone.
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
                lock.lock()
                subscriptions.removeAll { $0 === subscription }
                lock.unlock()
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
        var snapshotDelay: TimeInterval?
        lock.lock()
        switch event {
        case .output(let bytes):
            for sub in subscriptions where !sub.awaitingSnapshot {
                sub.frames.append(.output(bytes))
                sub.queuedBytes += bytes.count
                if sub.queuedBytes > Self.queueBudget {
                    // Fell too far behind: a snapshot is cheaper than the
                    // backlog, and the terminal never waits for a viewer.
                    let delay = fellBehind(sub)
                    snapshotDelay = min(snapshotDelay ?? delay, delay)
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
            if !subscriptions.isEmpty { snapshotDelay = 0 }
        case .snapshot(let bytes):
            for sub in subscriptions where sub.awaitingSnapshot {
                // The budget counts output after the snapshot only: a
                // snapshot larger than the budget must not count as
                // falling behind before the viewer has even read it.
                sub.frames = [.snapshot(bytes)]
                sub.queuedBytes = 0
                sub.awaitingSnapshot = false
                woken.append(sub)
            }
        case .closed:
            closed = true
            mirror = nil
            for sub in subscriptions {
                sub.frames.append(.closed)
                woken.append(sub)
            }
        }
        lock.unlock()
        for sub in woken { sub.wake() }
        // Never snapshot from here: the kernel holds the terminal lock.
        if let snapshotDelay { scheduleSnapshot(after: snapshotDelay) }
    }

    /// Drop a viewer's backlog and decide how soon its snapshot may come:
    /// at once the first time, then 0.5 s doubling to 8 s while it keeps
    /// falling behind within 30 s of the last time. Lock held.
    private func fellBehind(_ sub: Subscription) -> TimeInterval {
        sub.frames = []
        sub.queuedBytes = 0
        sub.awaitingSnapshot = true
        let now = Date()
        if let last = sub.lastFellBehind, now.timeIntervalSince(last) < 30 {
            sub.fellBehind += 1
        } else {
            sub.fellBehind = 1
        }
        sub.lastFellBehind = now
        return sub.fellBehind == 1 ? 0 : min(8, 0.5 * pow(2, Double(sub.fellBehind - 2)))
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
        let started = Date()
        let result = mirror.snapshot()
        switch result {
        case .delivered:
            // The kernel holds the terminal lock for this long: worth
            // knowing as scrollback grows.
            let elapsed = Date().timeIntervalSince(started) * 1000
            Self.log.notice("snapshot cut in \(elapsed, format: .fixed(precision: 1)) ms")
            // A viewer that fell behind after this snapshot's cut point
            // still needs one of its own; its own spacing applies.
            lock.lock()
            snapshotScheduled = false
            let stillWanted = self.mirror != nil && subscriptions.contains { $0.awaitingSnapshot }
            lock.unlock()
            if stillWanted { scheduleSnapshot(after: 0.5) }
        case .retryLater, .unavailable:
            // retryLater: an unfinished sequence too long to keep is still
            // arriving; it ends soon. unavailable: encoding failed (out of
            // memory) or the surface is going away, in which case `closed`
            // follows and the next attempt finds no mirror. Back off to
            // two seconds, never spinning.
            if attempt == 0 { Self.log.info("snapshot \(String(describing: result)), retrying") }
            let delay = min(2, 0.02 * pow(2, Double(min(attempt, 7))))
            snapshotQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.takeSnapshot(attempt: attempt + 1)
            }
        }
    }

    // MARK: - Viewers

    fileprivate func drain(_ sub: Subscription) -> [Frame] {
        lock.lock()
        let frames = sub.frames
        sub.frames = []
        sub.queuedBytes = 0
        lock.unlock()
        // Merge consecutive output here, off the kernel's thread, into one
        // growing buffer per run (appending to the previous frame's copy
        // would recopy the run for every event: quadratic in a flood).
        var merged: [Frame] = []
        var run = Data()
        for frame in frames {
            if case .output(let bytes) = frame {
                run.append(bytes)
                continue
            }
            if !run.isEmpty { merged.append(.output(run)); run = Data() }
            merged.append(frame)
        }
        if !run.isEmpty { merged.append(.output(run)) }
        return merged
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
        lock.unlock()
        // Stop the feed on the main thread, where subscribe starts it, and
        // only if nobody subscribed in the meantime. Clearing the kernel
        // callback takes the terminal lock: never on the kernel's thread.
        DispatchQueue.main.async { [self] in
            lock.lock()
            let stop = subscriptions.isEmpty ? mirror : nil
            if stop != nil { mirror = nil }
            lock.unlock()
            stop?.stop()
        }
    }
}
