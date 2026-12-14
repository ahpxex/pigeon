import Combine
import Foundation
import PigeonLink

/// One agent tab's chat as the phone shows it: the Mac's view of the
/// session (MacSession.agentViews) plus what only the phone knows — the
/// draft, messages on their way, and the last refusal.
///
/// A message becomes part of the conversation only when the agent reports
/// it — its hook, or its transcript in the timeline (a busy agent queues
/// it until its turn ends) — so until then it shows as "on its way". A
/// refused message goes back into the draft, with the Mac's reason.
@MainActor
final class AgentChatModel: ObservableObject {
    struct Outgoing: Identifiable, Equatable {
        let id = UUID()
        let text: String
        /// The newest exchange when it was sent: the message is the next
        /// prompt after it.
        let after: Int
        /// The timeline's prompts when it was sent: the message is a prompt
        /// that isn't one of them.
        let earlierPrompts: Set<String>
        var delivered = false
    }

    enum Mode: String { case chat, terminal }

    let session: MacSession
    let tabID: String

    /// Chat or the raw terminal; nil until the user picks (then agent tabs
    /// open as a chat, others as the terminal).
    @Published var mode: Mode?
    @Published var draft = ""
    @Published private(set) var outbox: [Outgoing] = []
    /// Why the last action was refused (shown under the composer).
    @Published var error: String?
    /// Requests with a decision on its way (their buttons are disabled).
    @Published private(set) var deciding: Set<String> = []
    @Published private(set) var view = Link.Agent.View()
    /// Timeline items (tools) shown opened up.
    @Published private(set) var expanded: Set<String> = []

    private var watching = false
    private var subscription: AnyCancellable?

    init(session: MacSession, tabID: String) {
        self.session = session
        self.tabID = tabID
        subscription = session.$agentViews
            .map { $0[tabID] }
            .removeDuplicates()
            .sink { [weak self] view in self?.received(view ?? Link.Agent.View()) }
    }

    func appear() {
        guard !watching else { return }
        watching = true
        session.watchAgent(tab: tabID)
        Automation.chatAppeared(self)
    }

    func disappear() {
        guard watching else { return }
        watching = false
        session.unwatchAgent(tab: tabID)
    }

    /// What the tab shows now.
    func shownMode(agentTab: Bool) -> Mode { mode ?? (agentTab ? .chat : .terminal) }

    private func received(_ view: Link.Agent.View) {
        defer { Automation.writeState() }
        self.view = view
        // A delivered message is done once the agent reported it as a
        // prompt (or, if the hook's prompt differs from what was typed,
        // once the agent finished a turn that started after it).
        outbox.removeAll { outgoing in
            guard outgoing.delivered else { return false }
            let later = view.exchanges.filter { $0.id > outgoing.after }
            let typed = outgoing.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if later.contains(where: { $0.prompt?.trimmingCharacters(in: .whitespacesAndNewlines) == typed }) {
                return true
            }
            if view.timeline.contains(where: { item in
                guard case .prompt(let text) = item.content, !outgoing.earlierPrompts.contains(item.id) else { return false }
                return text.trimmingCharacters(in: .whitespacesAndNewlines) == typed
            }) {
                return true
            }
            return view.status.state == .idle && later.contains(where: \.finished)
        }
    }

    func toggleExpanded(_ id: String) {
        if expanded.remove(id) == nil { expanded.insert(id) }
        Automation.writeState()
    }

    // MARK: What the composer may do

    /// Why a message can't be sent now, or nil. The Mac checks again (and
    /// also that the agent is the program in front).
    var composeProblem: String? {
        let status = view.status
        guard status.source != nil else { return "No coding agent has reported from this tab." }
        switch status.state {
        case .ended?: return "The agent's session ended."
        case nil: return "No coding agent is running in this tab."
        default: break
        }
        if !status.requests.isEmpty { return "Answer the request above first." }
        if status.attention != nil { return "The agent waits on its own prompt: answer it in the terminal." }
        return nil
    }

    var canInterrupt: Bool {
        view.status.state == .working || view.status.state == .awaitingApproval
    }

    // MARK: Actions

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, composeProblem == nil else { return }
        let prompts = view.timeline.filter { if case .prompt = $0.content { true } else { false } }.map(\.id)
        let outgoing = Outgoing(text: text, after: view.exchanges.last?.id ?? -1, earlierPrompts: Set(prompts))
        outbox.append(outgoing)
        draft = ""
        error = nil
        Task {
            let refusal = await session.perform(.send(tab: tabID, text: text))
            guard let index = outbox.firstIndex(where: { $0.id == outgoing.id }) else { return }
            if let refusal {
                outbox.remove(at: index)
                if draft.isEmpty { draft = text }
                error = refusal
            } else {
                outbox[index].delivered = true
                received(view)
            }
            Automation.writeState()
        }
    }

    func interrupt() {
        error = nil
        Task {
            if let refusal = await session.perform(.interrupt(tab: tabID)) { error = refusal }
            Automation.writeState()
        }
    }

    /// Decide a request; false (with `error` set) when the Mac refused.
    @discardableResult
    func decide(_ request: String, _ decision: Link.Agent.Decision) async -> Bool {
        guard !deciding.contains(request) else { return false }
        deciding.insert(request)
        error = nil
        defer {
            deciding.remove(request)
            Automation.writeState()
        }
        if let refusal = await session.perform(.decide(request: request, decision: decision)) {
            error = refusal
            return false
        }
        return true
    }
}
