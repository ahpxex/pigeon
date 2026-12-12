import AppKit

/// Shows an NSAlert for a window, or app-modal when there is none.
@MainActor
enum AlertPresenter {
    /// Sheet on `window` when there is one. Otherwise the alert runs
    /// app-modal from a run-loop block rather than from the caller's
    /// stack: callers are often GCD main-queue blocks (kernel callbacks
    /// hop there, notifications posted from them), and GCD never drains
    /// the main queue re-entrantly, so a modal session nested inside such
    /// a block would stall every wakeup/tick and the driver until it was
    /// dismissed. Same reasoning as TerminalLinkMenu.present.
    /// `completion` gets the response exactly once.
    static func present(
        _ alert: NSAlert,
        on window: NSWindow?,
        completion: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        if let window {
            alert.beginSheetModal(for: window, completionHandler: completion)
            return
        }
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                completion(alert.runModal())
            }
        }
        // perform only enqueues; it does not wake a sleeping run loop.
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
