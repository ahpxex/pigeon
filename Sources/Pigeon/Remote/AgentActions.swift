import Foundation

/// What a remote controller — the `pigeon` CLI, a paired iPhone — may do
/// to a coding-agent session, and the checks that make it safe. Every
/// controller goes through here, so a message from the phone gets exactly
/// the guards a message from the CLI gets.
///
/// Refusals are values; each caller words them for its own reader (the
/// CLI points at `pigeon screen`, the phone at its terminal view).
/// Checking who is asking (the CLI refuses callers inside Pigeon's own
/// terminals, the phone is a paired device) stays with the caller.
@MainActor
enum AgentActions {
    enum Refusal: Error, Equatable {
        /// No coding agent reported from the tab, or it ended.
        case noAgent
        /// The agent isn't the pty's foreground process group: it exited
        /// without a final hook (the shell is back in front) or runs in
        /// the background behind another program.
        case agentNotInForeground
        /// An approval, question or plan is pending in the tab: typed text
        /// would land in the agent's own dialog.
        case awaitingApproval(PermissionBroker.Request)
        /// The agent waits on a prompt of its own (`attention`).
        case needsInput(String)
        case emptyMessage
        /// Messages go in as a bracketed paste: a control character has no
        /// business in one, and ESC could end the paste early and turn the
        /// rest into keystrokes.
        case controlCharacter(Unicode.Scalar)
        case tooLong(limit: Int)
        /// The agent left the foreground between the paste and Enter;
        /// Enter was not pressed.
        case leftForegroundWhileSending
    }

    static let maxMessageLength = 20_000
    /// Time for the agent's TUI to take the paste in before Enter.
    static let pasteSettle: UInt64 = 150_000_000

    private static var store: AgentSessions { .shared }
    private static var broker: PermissionBroker { .shared }

    // MARK: Typing

    /// Why nothing may be typed into `tab` right now, or nil. Typing is
    /// only safe while the agent that reported in is the pty's foreground
    /// process group: after a crash or kill (no final hook) the shell is
    /// back in front and text would run as commands; with the agent in
    /// the background, text would go to whatever job is in front.
    static func typingProblem(_ tab: TerminalTab) -> Refusal? {
        guard let record = store.sessions[tab.surfaceView.agentSurfaceID], record.active else {
            return .noAgent
        }
        guard let agentGroup = record.agentProcessGroup,
              tab.surfaceView.foregroundProcessGroup == agentGroup
        else { return .agentNotInForeground }
        return nil
    }

    /// Why `tab` can't take a message now (typing, or a dialog that would
    /// swallow it), or nil.
    static func messageProblem(_ tab: TerminalTab) -> Refusal? {
        if let problem = typingProblem(tab) { return problem }
        let surfaceID = tab.surfaceView.agentSurfaceID
        if let request = broker.requests(for: surfaceID).first { return .awaitingApproval(request) }
        if let attention = store.sessions[surfaceID]?.attention { return .needsInput(attention) }
        return nil
    }

    /// The message as it will be sent (trimmed), or why it can't be.
    static func validate(message: String) -> Result<String, Refusal> {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return .failure(.emptyMessage) }
        if let control = message.unicodeScalars.first(where: isDisallowedControl) {
            return .failure(.controlCharacter(control))
        }
        guard message.count <= maxMessageLength else { return .failure(.tooLong(limit: maxMessageLength)) }
        return .success(message)
    }

    /// C0 (except newline and tab), DEL and C1 controls.
    static func isDisallowedControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x09: return false
        case 0x00..<0x20, 0x7F...0x9F: return true
        default: return false
        }
    }

    struct Sent {
        /// The agent was mid-turn: it queues the message until the turn
        /// ends.
        let wasBusy: Bool
    }

    /// Type `message` into the agent and press Enter: a bracketed paste,
    /// a pause for the TUI to take it in, a second foreground check, then
    /// Enter. Sends to one tab run one at a time, so two senders can't
    /// interleave into paste, paste, Enter.
    static func send(_ message: String, to tab: TerminalTab) async -> Result<Sent, Refusal> {
        let text: String
        switch validate(message: message) {
        case .success(let valid): text = valid
        case .failure(let refusal): return .failure(refusal)
        }
        return await serialized(tab) {
            if let problem = messageProblem(tab) { return .failure(problem) }
            let wasBusy = tab.isBusy
            tab.surfaceView.sendText(text)
            try? await Task.sleep(nanoseconds: pasteSettle)
            guard typingProblem(tab) == nil else { return .failure(.leftForegroundWhileSending) }
            ControlKeys.press("enter", on: tab.surfaceView)
            return .success(Sent(wasBusy: wasBusy))
        }
    }

    struct Interrupted {
        /// False for agents that fire no hook when interrupted (Claude
        /// Code): their state shows "working" until the next turn.
        let reportsInterrupts: Bool
    }

    /// Press Esc in the agent (interrupts its current turn). Queued behind
    /// a send in progress, so it can't land between its paste and Enter.
    static func interrupt(_ tab: TerminalTab) async -> Result<Interrupted, Refusal> {
        await serialized(tab) {
            if let problem = typingProblem(tab) { return .failure(problem) }
            ControlKeys.press("escape", on: tab.surfaceView)
            let source = store.sessions[tab.surfaceView.agentSurfaceID]?.source
            return .success(Interrupted(reportsInterrupts: source != ActivityHooks.Source.claudeCode.rawValue))
        }
    }

    /// The last action queued per surface; each waits for the one before.
    private static var tails: [String: Task<Void, Never>] = [:]

    private static func serialized<T>(
        _ tab: TerminalTab, _ body: @escaping @MainActor () async -> T
    ) async -> T {
        let surfaceID = tab.surfaceView.agentSurfaceID
        let previous = tails[surfaceID]
        let mine = Task { @MainActor () -> T in
            await previous?.value
            return await body()
        }
        let tail = Task<Void, Never> { @MainActor in _ = await mine.value }
        tails[surfaceID] = tail
        let result = await mine.value
        if tails[surfaceID] == tail { tails.removeValue(forKey: surfaceID) }
        return result
    }

    // MARK: Approvals

    enum DecisionRefusal: Error, Equatable {
        /// Already answered, withdrawn, or never existed.
        case noSuchRequest(String)
        /// `PermissionBroker.Request.problem(with:)`.
        case notApplicable(String)
        /// Answered by someone else between the lookup and the decision.
        case answeredMeanwhile(String)
    }

    /// Decide a pending approval, question or plan.
    static func decide(
        _ id: String, _ decision: PermissionBroker.Decision, by resolver: PermissionBroker.Resolver
    ) -> Result<PermissionBroker.Request, DecisionRefusal> {
        guard let request = broker.request(id: id) else { return .failure(.noSuchRequest(id)) }
        if let problem = request.problem(with: decision) { return .failure(.notApplicable(problem)) }
        guard broker.resolve(id: id, decision: decision, by: resolver) else {
            return .failure(.answeredMeanwhile(id))
        }
        return .success(request)
    }
}
