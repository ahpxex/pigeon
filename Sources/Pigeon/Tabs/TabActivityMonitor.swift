import AppKit

/// Applies coding-agent activity hooks to terminal tabs. Hooks are the
/// only source of truth for the sidebar spinner: terminal input, viewport
/// changes, foreground-process state, prompt detection, and silence never
/// infer or clear agent activity.
@MainActor
final class TabActivityMonitor {
    static let shared = TabActivityMonitor()

    struct Activity {
        /// The most recent accepted hook event for this tab.
        var lastEventAt: Date = .distantPast
        /// User prompts supplied by busy hooks, oldest first. The title
        /// summarizer uses these instead of sampling the terminal screen
        /// at Enter time.
        var recentSubmits: [Submit] = []
        /// Monotonic count of user submissions to the coding agent: a
        /// busy hook that starts a new work interval, or one carrying a
        /// prompt while work is already running (a queued follow-up).
        /// The title summarizer re-titles the tab once per submission.
        var submitCount = 0

        /// The conversation (host session id) and the agent's process
        /// group last reported for this tab, to tell a SessionStart that
        /// continues the running conversation from a new one.
        fileprivate var agentSessionID: String?
        fileprivate var agentGroup: pid_t?

        fileprivate var accumulatedWorkSeconds: TimeInterval = 0
        fileprivate var busyStartedAt: Date?
        /// `workSeconds` at the moment of the latest submission.
        fileprivate var workSecondsAtSubmit: TimeInterval = 0

        /// Hook-reported work time. A live busy interval continues to
        /// accrue without polling or inspecting terminal output.
        var workSeconds: TimeInterval {
            accumulatedWorkSeconds + (busyStartedAt.map {
                max(0, Date().timeIntervalSince($0))
            } ?? 0)
        }

        var isBusy: Bool { busyStartedAt != nil }

        /// Hook-reported work time since the latest submission — what
        /// decides whether that submission was substantial enough to
        /// re-title the tab for.
        var workSecondsSinceSubmit: TimeInterval {
            max(0, workSeconds - workSecondsAtSubmit)
        }
    }

    struct Submit {
        /// The `submitCount` this prompt was submitted as, so consumers
        /// can tell which prompts arrived after a point they recorded.
        let number: Int
        let prompt: String
    }

    private static let maxSubmitSnapshots = 3
    private static let maxSubmitLength = 1_200

    private var activities: [UUID: Activity] = [:]

    private init() {}

    func activity(for tabID: UUID) -> Activity? {
        activities[tabID]
    }

    /// Apply one hook report: the spinner/unread/outline state here, the
    /// conversation and waiting state in AgentSessions. `reporter` is the
    /// pid of the process that ran the hook, when it said. Returns false
    /// when the surface no longer exists, so the reporter receives a
    /// non-success response instead of mistaking a dropped event for an
    /// accepted one.
    @discardableResult
    func handle(_ report: HookReport, surfaceID: String, reporter: pid_t? = nil) -> Bool {
        let event = report.event
        let prompt = event == "busy" ? report.prompt : nil
        let source = report.source
        guard let (manager, tab) = TabManager.owner(ofAgentSurface: surfaceID)
        else { return false }

        let now = Date()
        var activity = activities[tab.id] ?? Activity()
        let wasBusy = activity.isBusy || tab.isBusy
        let outline = AgentOutlineStore.outline(for: surfaceID)
        let foreground = tab.surfaceView.foregroundProcessGroup
        // Same conversation in the same process: a SessionStart after a
        // compaction, not a new session. A resumed conversation in a new
        // process (different group) is a new session — that is when a
        // dead process's stale busy state must be cleared.
        let continuesSession = event == "ping"
            && report.sessionID != nil && report.sessionID == activity.agentSessionID
            && foreground != nil && foreground == activity.agentGroup
        if let id = report.sessionID {
            activity.agentSessionID = id
            activity.agentGroup = foreground
        }

        switch event {
        case "busy":
            let startsInterval = activity.busyStartedAt == nil
            // A turn the agent started itself (a background task finished)
            // is work, not a submission: no new title, no history entry.
            if (startsInterval && !report.selfStarted) || prompt != nil {
                activity.workSecondsAtSubmit = activity.workSeconds
                activity.submitCount += 1
            }
            if startsInterval {
                activity.busyStartedAt = now
            }
            activity.lastEventAt = now
            if let prompt {
                record(prompt: prompt, in: &activity)
                outline.append(prompt: prompt, source: source)
            }
            tab.isBusy = true

        case "idle":
            finishBusyInterval(in: &activity, at: now)
            activity.lastEventAt = now
            outline.endSession()
            tab.isBusy = false
            if wasBusy, !isViewed(tab, in: manager) {
                tab.hasUnread = true
            }

        case "attention":
            // Waiting on the user is not a busy/idle transition; only the
            // session record cares (AgentSessions).
            break

        case "ping" where continuesSession:
            activity.lastEventAt = now

        default: // ping: a new idle session baseline
            // A new session also repairs stale state from a previous
            // process that died without delivering idle. Do not count
            // that unknown gap as real work time.
            activity.busyStartedAt = nil
            activity.lastEventAt = now
            outline.endSession()
            tab.isBusy = false
        }

        activities[tab.id] = activity
        AgentSessions.shared.record(
            report, surfaceID: surfaceID,
            foregroundGroup: foreground,
            reporter: reporter,
            continuesSession: continuesSession)
        return true
    }

    func remove(tabID: UUID, surfaceID: String) {
        activities.removeValue(forKey: tabID)
        AgentOutlineStore.remove(surfaceID: surfaceID)
        PermissionBroker.shared.releaseAll(surfaceID: surfaceID)
        AgentSessions.shared.remove(surfaceID: surfaceID)
        ConversationMemory.shared.forget(surface: surfaceID)
    }

    /// The user is looking at this tab right now: it is selected in a
    /// key window of the active app. Finishing work anywhere else leaves
    /// an unread mark.
    private func isViewed(_ tab: TerminalTab, in manager: TabManager) -> Bool {
        NSApp.isActive
            && manager.selectedTabID == tab.id
            && tab.surfaceView.window?.isKeyWindow == true
    }

    private func finishBusyInterval(in activity: inout Activity, at now: Date) {
        guard let started = activity.busyStartedAt else { return }
        activity.accumulatedWorkSeconds += max(0, now.timeIntervalSince(started))
        activity.busyStartedAt = nil
    }

    private func record(prompt: String, in activity: inout Activity) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // A prompt always counts as a submission (see the busy case), so
        // the current count is this prompt's number.
        activity.recentSubmits.append(Submit(
            number: activity.submitCount,
            prompt: String(trimmed.prefix(Self.maxSubmitLength))))
        if activity.recentSubmits.count > Self.maxSubmitSnapshots {
            activity.recentSubmits.removeFirst(
                activity.recentSubmits.count - Self.maxSubmitSnapshots)
        }
    }
}
