import AppKit
import os

/// Applies coding-agent activity hooks to terminal tabs. Hooks are the
/// only source of truth for the sidebar spinner: terminal input, viewport
/// changes, foreground-process state, prompt detection, and silence never
/// infer or clear agent activity.
@MainActor
final class TabActivityMonitor {
    static let shared = TabActivityMonitor()
    /// Every hook event and what it did to the tab, so a spinner that is
    /// off while an agent works can be traced to the event that turned it
    /// off (`/usr/bin/log stream --predicate 'category == "activity"'`).
    private static let log = Logger(subsystem: "dev.ahpx.pigeon", category: "activity")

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
        /// The tab's agent: the process that ran its hooks (see
        /// `agentProcess(in:source:)`). Another agent it runs — Codex
        /// through a plugin, `claude -p` from a tool — inherits the tab's
        /// environment and reports here too; its events are not the tab's.
        fileprivate var agentProcess: pid_t?
        /// A turn of the agent's is running (busy, not yet idle).
        fileprivate var turnActive = false
        /// Background subagents (Claude Code) that were still running when
        /// the agent's last turn ended. The tab stays busy until the turn
        /// that takes their reports ends, or each of them has stopped.
        fileprivate var backgroundSubagents: Set<String> = []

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
        let foreground = tab.surfaceView.foregroundProcessGroup
        // The reporter is still running (it waits for this answer), so its
        // parents can be read.
        let (chain, insideApp) = reporter.map { ProcessAncestry.chain(of: $0, app: getpid()) } ?? ([], false)
        // Only a process in a Pigeon tab can be the tab's agent; a reporter
        // outside (the variables copied elsewhere) says nothing about it.
        let agent = insideApp ? Self.agentProcess(in: chain, source: source) : nil
        // While the tab's agent runs, the tab is its: other reporters with
        // this tab's environment must not stop the spinner, end the
        // conversation or show up in the tab's history.
        if let reason = Self.foreignReason(
            agent: agent, chain: chain, insideApp: insideApp, foreground: foreground,
            owner: activity.agentProcess, reporterKnown: reporter != nil
        ) {
            Self.log.info("""
                \(event, privacy: .public) from \(source ?? "?", privacy: .public) \
                (\(report.hostEvent ?? "-", privacy: .public)) session \(report.sessionID ?? "-", privacy: .public) \
                tab \(tab.id.uuidString.prefix(8), privacy: .public): ignored, \(reason, privacy: .public) \
                chain \(chain.map { "\($0.pid)/\($0.name)" }.joined(separator: " < "), privacy: .public)
                """)
            return true
        }
        let outline = AgentOutlineStore.outline(for: surfaceID)
        // Same conversation in the same process: a SessionStart after a
        // compaction, not a new session. A resumed conversation in a new
        // process is a new session — that is when a dead process's stale
        // busy state must be cleared. (Without a reporter pid — an older
        // reporter script — the foreground group stands in for the process.)
        let sameProcess = if let agent, let owner = activity.agentProcess {
            agent == owner
        } else {
            foreground != nil && foreground == activity.agentGroup
        }
        let continuesSession = event == "ping"
            && report.sessionID != nil && report.sessionID == activity.agentSessionID
            && sameProcess
        if let agent { activity.agentProcess = agent }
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
            activity.turnActive = true
            tab.isBusy = true

        case "idle":
            activity.turnActive = false
            activity.lastEventAt = now
            outline.endSession()
            // The turn is over, the work may not be: background subagents
            // the agent left running keep the tab busy.
            activity.backgroundSubagents = report.ended ? [] : Set(report.runningSubagents ?? [])
            if activity.backgroundSubagents.isEmpty {
                settle(tab, in: manager, activity: &activity, wasBusy: wasBusy, at: now)
            }

        case "subagent":
            // A subagent stopped. Only the background ones the last turn
            // left running matter; when the last of them is gone with no
            // turn running (killed: no turn takes its report), work is over.
            guard let id = report.agentID, activity.backgroundSubagents.remove(id) != nil else { break }
            activity.lastEventAt = now
            if activity.backgroundSubagents.isEmpty, !activity.turnActive {
                settle(tab, in: manager, activity: &activity, wasBusy: wasBusy, at: now)
            }

        case "attention":
            // Waiting on the user is not a busy/idle transition; only the
            // session record cares (AgentSessions).
            break

        case "transcript":
            // The session's file is there now (pi, AgentSessions): nothing
            // about the run changes.
            break

        case "ping" where continuesSession:
            activity.lastEventAt = now

        default: // ping: a new idle session baseline
            // A new session also repairs stale state from a previous
            // process that died without delivering idle. Do not count
            // that unknown gap as real work time.
            activity.busyStartedAt = nil
            activity.turnActive = false
            activity.backgroundSubagents = []
            activity.lastEventAt = now
            outline.endSession()
            tab.isBusy = false
        }

        activities[tab.id] = activity
        Self.log.info("""
            \(event, privacy: .public) from \(source ?? "?", privacy: .public) \
            (\(report.hostEvent ?? "-", privacy: .public)) session \(report.sessionID ?? "-", privacy: .public) \
            reporter \(reporter.map { String($0) } ?? "-", privacy: .public) \
            foreground \(foreground.map { String($0) } ?? "-", privacy: .public) \
            tab \(tab.id.uuidString.prefix(8), privacy: .public): \
            busy \(wasBusy, privacy: .public) → \(tab.isBusy, privacy: .public)\
            \(continuesSession ? ", continues the session" : "", privacy: .public)\
            \(report.selfStarted ? ", a turn the agent started" : "", privacy: .public)\
            \(activity.backgroundSubagents.isEmpty ? "" : ", waiting on background subagents \(activity.backgroundSubagents.sorted())", privacy: .public) \
            agent \(agent.map { String($0) } ?? "-", privacy: .public) \
            chain \(chain.map { "\($0.pid)/\($0.name)" }.joined(separator: " < "), privacy: .public)\
            \(insideApp ? "" : " (outside Pigeon)", privacy: .public)
            """)
        // A subagent's stop is the spinner's business only: the
        // conversation, its waiting state and the typing guard follow the
        // agent's own turns.
        guard event != "subagent" else { return true }
        AgentSessions.shared.record(
            report, surfaceID: surfaceID,
            foregroundGroup: foreground,
            reporter: reporter,
            agent: agent,
            continuesSession: continuesSession)
        return true
    }

    /// The agent process behind a hook report, from the reporter's parents
    /// (nearest first). pi's extension reports its own pid. Claude Code and
    /// Codex run the reporter script through a shell (bash -c, zsh -c,
    /// the script's own sh), so the agent is the first process above it
    /// that isn't one — measured: Claude Code 2.1.346 runs hooks with
    /// bash, Codex 0.177 with zsh, each in a process group of its own.
    static func agentProcess(in chain: [ProcessAncestry.Ancestor], source: String?) -> pid_t? {
        if source == "pi" { return chain.first?.pid }
        return chain.first { !shells.contains($0.name.hasPrefix("-") ? String($0.name.dropFirst()) : $0.name) }?.pid
    }

    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "mksh", "fish", "tcsh", "csh"]

    /// Why a report isn't the tab's agent's, or nil when it is (or can't
    /// be told apart). Once the tab's agent is known, and for as long as
    /// it runs in Pigeon, only two reporters speak for the tab: that agent,
    /// and another agent that has taken the terminal's foreground (claude
    /// suspended with Ctrl+Z, codex started in front). Everything else with
    /// the tab's environment is ignored:
    ///   - an agent the tab's agent runs as a tool (`claude -p`): the
    ///     tab's agent is among its parents;
    ///   - one outside Pigeon's process tree — the Codex plugin's broker,
    ///     started detached, outlives the command that started it, and its
    ///     Codex reports from under launchd; so does Codex's own daemon;
    ///   - another agent in the tab, in the background.
    /// When the agent has exited (or none is known yet) the next one takes
    /// over; reporters that don't say who they are (older scripts) can't be
    /// checked and are taken as before.
    static func foreignReason(
        agent: pid_t?, chain: [ProcessAncestry.Ancestor], insideApp: Bool,
        foreground: pid_t?, owner: pid_t?, reporterKnown: Bool
    ) -> String? {
        guard reporterKnown, let owner, agent != owner,
              ProcessAncestry.origin(of: owner, app: getpid()) == .insidePigeon
        else { return nil }
        if chain.contains(where: { $0.pid == owner }) {
            return "from agent \(agent.map { String($0) } ?? "-") run by the tab's agent \(owner)"
        }
        guard insideApp else {
            return "from outside Pigeon while the tab's agent \(owner) runs"
        }
        let group = agent.flatMap { agent in chain.first { $0.pid == agent }?.group }
        guard let group, group == foreground else {
            return "from agent \(agent.map { String($0) } ?? "-") in the background while the tab's agent \(owner) runs"
        }
        return nil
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

    /// The agent's work is over: stop the spinner, and mark the tab
    /// unread when it was working and nobody was looking.
    private func settle(
        _ tab: TerminalTab, in manager: TabManager, activity: inout Activity, wasBusy: Bool, at now: Date
    ) {
        finishBusyInterval(in: &activity, at: now)
        tab.isBusy = false
        if wasBusy, !isViewed(tab, in: manager) {
            tab.hasUnread = true
        }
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
