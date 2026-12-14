import Combine
import Foundation
import os
import PigeonTranscript

/// What each coding-agent session (pi / Claude Code / Codex running in a
/// Pigeon tab) is doing, built from hook reports only: the conversation
/// so far (prompts and final replies), whether it waits on the user, and
/// an append-only event feed that remote controllers poll with a cursor.
///
/// Keyed by surface id (the tab's PIGEON_SURFACE_ID). In memory only,
/// like the rest of the hook state.
@MainActor
final class AgentSessions {
    static let shared = AgentSessions()

    struct Exchange {
        /// Stable within the session (1, 2, 3…): exchanges are trimmed to
        /// the last `maxExchanges`, so positions shift and can't name one.
        let id: Int
        var prompt: String?
        var reply: String?
        let startedAt: Date
        var finishedAt: Date?
    }

    struct Session {
        var source: String
        /// False once the agent has gone: it reported the session's end
        /// and exited (see `endsWhenExits`).
        var active = true
        /// The agent's process (TabActivityMonitor.agentProcess), when the
        /// reporter said who it is.
        var agentProcess: pid_t?
        /// The agent reported the session's end but was still running:
        /// the session ends when it exits.
        var endPending = false
        /// The pty's foreground process group when the agent last
        /// reported in — the agent itself. Typing into the tab is only
        /// safe while this is still the foreground group; otherwise the
        /// text would land in whatever replaced it (usually the shell,
        /// after the agent crashed or was killed without a final hook).
        var agentProcessGroup: pid_t?
        /// Set while the agent is blocked on a question/dialog.
        var attention: String?
        var exchanges: [Exchange] = []
        /// The conversation's transcript, once a report named one Pigeon
        /// may read (see `adoptTranscript`), and what it was taken from.
        var transcript: TranscriptSource?
        var transcriptClaim: TranscriptClaim?
        private var lastExchangeID = 0

        init(source: String) { self.source = source }

        mutating func append(prompt: String?, reply: String?, at date: Date, finished: Bool) {
            lastExchangeID += 1
            exchanges.append(Exchange(
                id: lastExchangeID, prompt: prompt, reply: reply,
                startedAt: date, finishedAt: finished ? date : nil))
        }
    }

    enum State: String {
        case idle
        case working
        case awaitingApproval = "awaiting_approval"
        case needsInput = "needs_input"
        case ended
    }

    struct Event {
        enum Kind: String {
            case started
            case working
            case finished
            case needsInput = "needs_input"
            case approval
            case approvalResolved = "approval_resolved"
            case ended
        }

        let seq: Int
        let at: Date
        let surfaceID: String
        /// The tab's short id and the agent, captured when the event
        /// happened: by the time someone reads the event the tab (and its
        /// session) may be gone.
        let session: String?
        let source: String?
        let kind: Kind
        let text: String?
        var approvalID: String?
        /// tool | question | plan (PermissionBroker.Request.Kind.name)
        var approvalKind: String?
    }

    static let maxExchanges = 20
    static let maxPromptLength = 4_000
    static let maxReplyLength = 20_000
    static let maxEvents = 500

    /// Where each agent keeps transcripts; the driver points them at test
    /// directories.
    static var transcriptRoots = Dictionary(uniqueKeysWithValues: TranscriptFormat.allCases.map { ($0, $0.defaultRoot()) })

    private(set) var sessions: [String: Session] = [:] {
        didSet { changes.send() }
    }

    /// Fires after any session or approval changes (on the main actor),
    /// for views of the state that live outside SwiftUI (the phone's tab
    /// list).
    let changes = PassthroughSubject<Void, Never>()
    /// Surfaces whose agent was started by `pigeon new` and hasn't
    /// reported in yet, with when it was started — see
    /// ControlContext.key(). The first hook ends it, and so does time:
    /// an agent that never reports (no hooks, quit, replaced by another
    /// program) must not leave the tab open to key presses for good.
    private var launched: [String: Date] = [:]
    static let launchKeyWindow: TimeInterval = 10 * 60
    private var log: [Event] = []
    /// Sequence numbers start at this run's launch time in milliseconds,
    /// so they keep increasing across restarts: a cursor a client kept
    /// from an earlier run is always older than every event of this one
    /// (an in-memory counter restarting at 0 made such a cursor look
    /// newer than everything, and `events --since` went silent).
    let runStart = Int(Date().timeIntervalSince1970 * 1000)
    private(set) lazy var lastSeq = runStart

    /// How a client's cursor relates to what this run still has.
    enum CursorStatus: Equatable {
        case current
        /// Issued by an earlier run; events before this launch are gone.
        case restarted
        /// Ahead of anything issued (not from this Pigeon).
        case unknown
        /// This many events after the cursor fell out of the log.
        case dropped(Int)
    }

    func cursorStatus(_ seq: Int) -> CursorStatus {
        if seq > lastSeq { return .unknown }
        if seq < runStart { return .restarted }
        if let first = log.first, first.seq > seq + 1 { return .dropped(first.seq - seq - 1) }
        return .current
    }
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Agents whose session's end waits for them to exit, by surface.
    private var exitWatchers: [String: DispatchSourceProcess] = [:]
    /// Each waiter's timeout, cancelled when an event answers it first —
    /// otherwise every answered long-poll leaves a task asleep for the
    /// rest of its --wait (up to 600 s).
    private var waiterTimeouts: [UUID: Task<Void, Never>] = [:]

    private init() {}

    // MARK: Hook input

    /// Apply a hook report for a surface that exists. `foregroundGroup` is
    /// the pty's foreground process group right now; `reporter` is the
    /// process that ran the hook (nil from reporters that predate it).
    func record(
        _ report: HookReport, surfaceID: String, foregroundGroup: pid_t?, reporter: pid_t?,
        agent: pid_t? = nil, continuesSession: Bool = false
    ) {
        let now = Date()
        launched.removeValue(forKey: surfaceID)
        var session = sessions[surfaceID] ?? Session(source: report.source ?? "agent")
        let isNew = sessions[surfaceID] == nil || !session.active
        if let source = report.source { session.source = source }
        adoptTranscript(from: report, into: &session, surfaceID: surfaceID)
        if let agent { session.agentProcess = agent }
        if !report.ended {
            session.endPending = false
            // Hooks normally fire while the agent owns the terminal, but
            // an agent run in the background (`claude -p … &`) reports
            // while the shell — or another job, a python REPL, an editor —
            // is in front. The foreground group is the agent's only if it
            // is a job the shell started AND the reporting process runs in
            // it (itself or through its parents); otherwise nothing may be
            // typed into this tab.
            session.agentProcessGroup = foregroundGroup.flatMap { group in
                guard ProcessAncestry.isShellJob(foregroundGroup: group, app: getpid()),
                      let reporter,
                      ProcessAncestry.lineage(of: reporter, app: getpid(), includesGroup: group)
                else { return nil }
                return group
            }
        }

        switch report.event {
        case "ping" where continuesSession && session.active:
            // The running conversation carries on (after a compaction):
            // not a new session, nothing to announce.
            sessions[surfaceID] = session
            return

        case "ping":
            session.active = true
            session.attention = nil
            sessions[surfaceID] = session
            emit(.started, surfaceID: surfaceID, text: nil)
            return

        case "busy":
            if isNew { session.active = true }
            session.attention = nil
            if let prompt = report.prompt {
                session.append(
                    prompt: String(prompt.prefix(Self.maxPromptLength)), reply: nil, at: now, finished: false)
                trim(&session)
                sessions[surfaceID] = session
                emit(.working, surfaceID: surfaceID, text: prompt)
                return
            }

        case "idle":
            session.attention = nil
            if let reply = report.reply.map({ String($0.prefix(Self.maxReplyLength)) }) {
                if let last = session.exchanges.indices.last,
                   session.exchanges[last].reply == nil {
                    session.exchanges[last].reply = reply
                    session.exchanges[last].finishedAt = now
                } else {
                    session.append(prompt: nil, reply: reply, at: now, finished: true)
                    trim(&session)
                }
            } else if let last = session.exchanges.indices.last,
                      session.exchanges[last].finishedAt == nil {
                session.exchanges[last].finishedAt = now
            }
            // A session's end isn't always the agent's: Codex ends the
            // session when the user rewinds and goes on with the same id
            // at the next prompt; Claude Code's /clear starts another at
            // once. While the agent runs, the session stays (idle — the
            // typing guard still wants it in front); it ends when the
            // agent exits. Without the agent's identity it ends now.
            let ends = report.ended && !(session.agentProcess.map { endsWhenExits($0, surfaceID: surfaceID) } ?? false)
            if report.ended, !ends { session.endPending = true }
            if ends {
                session.active = false
                session.agentProcessGroup = nil
            }
            sessions[surfaceID] = session
            if ends {
                emit(.ended, surfaceID: surfaceID, text: nil)
            } else {
                emit(.finished, surfaceID: surfaceID, text: report.reply)
            }
            return

        case "transcript":
            // pi names its session file before writing it, and in a
            // directory it has never been used in, the file's folder is
            // made with the first message too: the path couldn't be taken
            // then. This report says the file is there — taken above.
            break

        case "attention":
            if report.attentionCleared {
                session.attention = nil
            } else if report.isBlockingAttention {
                let message = report.message ?? "waiting for your input"
                session.attention = message
                sessions[surfaceID] = session
                emit(.needsInput, surfaceID: surfaceID, text: message)
                return
            }

        default:
            break
        }
        sessions[surfaceID] = session
    }

    /// The report a session's transcript was taken from: the host's
    /// session, its format, and the path as reported.
    struct TranscriptClaim: Equatable {
        var sessionID: String
        var format: TranscriptFormat
        var path: String?
    }

    private static let transcriptLog = Logger(subsystem: "dev.ahpx.pigeon", category: "transcript")

    /// Reports reach here only from the tab's own agent (TabActivityMonitor
    /// ignores the rest), and the path they name is only taken where that
    /// agent (Claude Code, Codex) keeps transcripts, named after the
    /// reporting session (TranscriptLocation).
    ///
    /// A new conversation (another session id, or another agent) drops
    /// the previous transcript, even when its own can't be read. Within a
    /// conversation the transcript follows the path reported: Codex keeps
    /// the session id when the user rewinds, but goes on in a new file. A
    /// path that can't be read yet (Claude Code makes the directory with
    /// the first message) is tried again on the next report; a report
    /// without a path changes nothing.
    private func adoptTranscript(from report: HookReport, into session: inout Session, surfaceID: String) {
        guard let format = report.source.flatMap(TranscriptFormat.init(rawValue:)), let root = Self.transcriptRoots[format] else {
            if report.source != nil { session.transcript = nil; session.transcriptClaim = nil }
            return
        }
        guard let sessionID = report.sessionID else { return }
        let claim = TranscriptClaim(sessionID: sessionID, format: format, path: report.transcriptPath)
        if let last = session.transcriptClaim, last.sessionID == sessionID, last.format == format {
            guard let path = claim.path, path != last.path || session.transcript == nil else { return }
        }
        let previous = (session.transcriptClaim, session.transcript)
        session.transcriptClaim = claim
        session.transcript = claim.path.flatMap {
            TranscriptLocation.validated(path: $0, sessionID: sessionID, format: format, root: root)
        }
        // Logged when the outcome changes, not on every hook while a path
        // stays unreadable.
        guard previous.0 != claim || previous.1 != session.transcript else { return }
        let reading = session.transcript != nil, path = claim.path ?? "(no path)"
        Self.transcriptLog.info("""
            \(format.rawValue, privacy: .public) session \(sessionID, privacy: .public) surface \(surfaceID, privacy: .public): \
            \(reading ? "reading" : "not reading", privacy: .public) \
            \(path, privacy: .public)
            """)
    }

    func markLaunched(surfaceID: String) {
        launched[surfaceID] = Date()
    }

    /// Started by `pigeon new`, not reported in yet, and recently.
    func isAwaitingLaunchedAgent(surfaceID: String) -> Bool {
        guard let started = launched[surfaceID] else { return false }
        return Date().timeIntervalSince(started) < Self.launchKeyWindow
    }

    /// Watches `pid` for its exit, which ends the session if its end is
    /// still pending then; false when it has already gone. A kernel event
    /// (kqueue), not polling — and a fact about the process, like the
    /// typing guard's foreground check, not a guess at activity.
    private func endsWhenExits(_ pid: pid_t, surfaceID: String) -> Bool {
        exitWatchers.removeValue(forKey: surfaceID)?.cancel()
        let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        watcher.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.agentExited(pid, surfaceID: surfaceID) }
        }
        exitWatchers[surfaceID] = watcher
        watcher.resume()
        // Checked after watching starts, so an exit in between isn't missed.
        guard kill(pid, 0) == 0 || errno != ESRCH else {
            exitWatchers.removeValue(forKey: surfaceID)?.cancel()
            return false
        }
        return true
    }

    private func agentExited(_ pid: pid_t, surfaceID: String) {
        exitWatchers.removeValue(forKey: surfaceID)?.cancel()
        guard var session = sessions[surfaceID], session.active, session.endPending, session.agentProcess == pid
        else { return }
        session.active = false
        session.endPending = false
        session.agentProcessGroup = nil
        sessions[surfaceID] = session
        emit(.ended, surfaceID: surfaceID, text: nil)
    }

    /// The tab is gone.
    func remove(surfaceID: String) {
        exitWatchers.removeValue(forKey: surfaceID)?.cancel()
        launched.removeValue(forKey: surfaceID)
        guard let session = sessions[surfaceID] else { return }
        // Emitted while the session (and tab) still exist, so the event
        // records whose it was.
        if session.active { emit(.ended, surfaceID: surfaceID, text: "tab closed") }
        sessions.removeValue(forKey: surfaceID)
    }

    // MARK: Approvals (from PermissionBroker)

    func approvalRequested(_ request: PermissionBroker.Request) {
        var event = makeEvent(.approval, surfaceID: request.surfaceID, text: request.summaryLine)
        event.approvalID = request.id
        event.approvalKind = request.kind.name
        append(event)
    }

    func approvalResolved(
        _ request: PermissionBroker.Request,
        decision: PermissionBroker.Decision,
        by resolver: PermissionBroker.Resolver
    ) {
        var event = makeEvent(
            .approvalResolved, surfaceID: request.surfaceID,
            text: "\(decision.label) \(resolver.label)")
        event.approvalID = request.id
        event.approvalKind = request.kind.name
        append(event)
    }

    // MARK: Queries

    func state(of surfaceID: String, isBusy: Bool) -> State? {
        guard let session = sessions[surfaceID] else { return nil }
        if !session.active { return .ended }
        if !PermissionBroker.shared.requests(for: surfaceID).isEmpty { return .awaitingApproval }
        if session.attention != nil { return .needsInput }
        return isBusy ? .working : .idle
    }

    func events(after seq: Int) -> [Event] {
        // An unknown (future) cursor gets everything rather than nothing.
        let floor = seq > lastSeq ? Int.min : seq
        return log.filter { $0.seq > floor }
    }

    /// Events after `seq`, waiting up to `timeout` seconds for the first
    /// one if there are none yet.
    func waitForEvents(after seq: Int, timeout: TimeInterval) async -> [Event] {
        let existing = events(after: seq)
        guard existing.isEmpty, timeout > 0 else { return existing }
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters[id] = continuation
            waiterTimeouts[id] = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.waiterTimeouts.removeValue(forKey: id)
                self.waiters.removeValue(forKey: id)?.resume()
            }
        }
        return events(after: seq)
    }

    // MARK: Private

    private func trim(_ session: inout Session) {
        if session.exchanges.count > Self.maxExchanges {
            session.exchanges.removeFirst(session.exchanges.count - Self.maxExchanges)
        }
    }

    private func makeEvent(_ kind: Event.Kind, surfaceID: String, text: String?) -> Event {
        lastSeq += 1
        return Event(
            seq: lastSeq, at: Date(), surfaceID: surfaceID,
            session: TabManager.tab(agentSurfaceID: surfaceID).map(ControlText.shortID),
            source: sessions[surfaceID]?.source,
            kind: kind, text: text)
    }

    private func emit(_ kind: Event.Kind, surfaceID: String, text: String?) {
        append(makeEvent(kind, surfaceID: surfaceID, text: text))
    }

    private func append(_ event: Event) {
        defer { changes.send() }
        log.append(event)
        if log.count > Self.maxEvents { log.removeFirst(log.count - Self.maxEvents) }
        let pending = waiters
        waiters.removeAll()
        for timeout in waiterTimeouts.values { timeout.cancel() }
        waiterTimeouts.removeAll()
        for continuation in pending.values { continuation.resume() }
    }
}
