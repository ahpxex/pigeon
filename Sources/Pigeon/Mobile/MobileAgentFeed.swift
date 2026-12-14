import Combine
import Foundation
import PigeonLink
import PigeonText
import PigeonTranscript

/// Coding-agent sessions as paired phones watch them (`Link.Agent`): the
/// conversation, the state, and the approvals, questions and plans
/// waiting in a tab — and the phone's actions on them, through the same
/// guarded path as the `pigeon` CLI (AgentActions).
///
/// A phone connection watches tabs; a new watch gets the whole session,
/// after that only what changed (the status, new or changed exchanges,
/// and the timeline's new or changed items). Change signals (sessions and
/// approvals, the watched tabs' busy marks, tabs closing, transcripts the
/// agent appended to) settle for a moment and are coalesced, as in
/// MobileTabFeed; nothing polls.
///
/// The timeline comes from the agent's transcript (MobileTranscripts),
/// for sessions whose transcript Pigeon may read (AgentSessions); the
/// exchanges, from hooks, are always sent too — the phone's outbox goes
/// by them, and they are all there is for agents without a timeline.
@MainActor
final class MobileAgentFeed {
    static let shared = MobileAgentFeed()

    /// Delivers an update to the phone; false once that connection is
    /// gone (the watch is dropped).
    typealias Push = (Link.Agent.Update) -> Bool

    private struct Watch {
        let push: Push
        var exchanges: [Int: Link.Agent.Exchange] = [:]
        var status: Link.Agent.Status?
        var firstID: Int?
        /// The timeline the phone has.
        var items: [String: Link.Agent.Item] = [:]
        var order: [String] = []
        var hasOlder = false
    }

    /// Per phone connection (MobileLink.Connection.id), per tab id.
    private var watches: [UUID: [String: Watch]] = [:]
    private var fixed: Set<AnyCancellable> = []
    private var perTab: Set<AnyCancellable> = []
    private var pending: DispatchWorkItem?
    private static let settle: TimeInterval = 0.15

    private init() {}

    // MARK: Watching

    func watch(tab: String, by watcher: UUID, push: @escaping Push) {
        var watch = Watch(push: push)
        let (update, _) = makeUpdate(tab: tab, against: &watch, reset: true)
        guard push(update) else {
            // Building the update may have started following a transcript.
            if watches.isEmpty { MobileTranscripts.shared.keep(only: []) }
            return
        }
        let wasIdle = watches.isEmpty
        watches[watcher, default: [:]][tab] = watch
        if wasIdle { start() } else { observeTabs() }
    }

    func unwatch(tab: String, by watcher: UUID) {
        watches[watcher]?.removeValue(forKey: tab)
        if watches[watcher]?.isEmpty == true { watches.removeValue(forKey: watcher) }
        changedWatches()
    }

    func unwatchAll(by watcher: UUID) {
        guard watches.removeValue(forKey: watcher) != nil else { return }
        changedWatches()
    }

    private func changedWatches() {
        if watches.isEmpty { stop() } else { observeTabs() }
    }

    private func start() {
        let poke: () -> Void = { [weak self] in self?.scheduleRefresh() }
        AgentSessions.shared.changes.sink { _ in poke() }.store(in: &fixed)
        TabManager.registryChanged.sink { _ in poke() }.store(in: &fixed)
        MobileTranscripts.shared.changes.sink { _ in poke() }.store(in: &fixed)
        observeTabs()
    }

    private func stop() {
        fixed.removeAll()
        perTab.removeAll()
        MobileTranscripts.shared.keep(only: [])
        pending?.cancel()
        pending = nil
    }

    /// The watched tabs' own changes (busy starts and ends), and their
    /// transcripts: only those stay followed.
    private func observeTabs() {
        perTab.removeAll()
        let ids = Set(watches.values.flatMap(\.keys))
        for id in ids {
            guard let (_, tab) = MobileTabFeed.owner(of: id) else { continue }
            tab.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &perTab)
        }
        MobileTranscripts.shared.keep(only: Set(ids.compactMap(Self.transcript)))
    }

    private func scheduleRefresh() {
        guard pending == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.refresh()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle, execute: item)
    }

    private func refresh() {
        for (watcher, tabs) in watches {
            for (tab, var watch) in tabs {
                let (update, changed) = makeUpdate(tab: tab, against: &watch, reset: false)
                guard changed else { continue }
                if watch.push(update) {
                    watches[watcher]?[tab] = watch
                } else {
                    watches.removeValue(forKey: watcher)
                    break
                }
            }
        }
        if watches.isEmpty { stop() } else { observeTabs() }
    }

    // MARK: Building updates

    /// The update that brings a phone from what `watch` says it has to
    /// the current session, recording it in `watch`; and whether
    /// anything differs.
    private func makeUpdate(
        tab id: String, against watch: inout Watch, reset: Bool
    ) -> (Link.Agent.Update, Bool) {
        let (status, exchanges) = Self.session(tab: id)
        let newer = reset ? exchanges : exchanges.filter { watch.exchanges[$0.id] != $0 }
        let firstID = exchanges.first?.id
        let timeline = Self.timelineChange(tab: id, against: &watch, reset: reset)
        let changed = reset || !newer.isEmpty || status != watch.status || firstID != watch.firstID
            || timeline != nil
        watch.exchanges = Dictionary(uniqueKeysWithValues: exchanges.map { ($0.id, $0) })
        watch.status = status
        watch.firstID = firstID
        return (Link.Agent.Update(tab: id, reset: reset, status: status, exchanges: newer, firstID: firstID,
                                  timeline: timeline), changed)
    }

    /// The tab's timeline change for a phone that has what `watch` says:
    /// the window's order and the items that are new or changed (all of
    /// them on a reset); nil when nothing changed. The window is bounded
    /// in bytes (TranscriptFile), so a reset is too.
    private static func timelineChange(
        tab id: String, against watch: inout Watch, reset: Bool
    ) -> Link.Agent.Timeline? {
        let window = transcript(of: id).flatMap { MobileTranscripts.shared.window(for: $0) }
        let items = window?.items ?? []
        let order = items.map(\.id)
        let hasOlder = window?.hasOlder ?? false
        let changed = reset ? items : items.filter { watch.items[$0.id] != $0 }
        defer {
            watch.items = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            watch.order = order
            watch.hasOlder = hasOlder
        }
        if reset { return items.isEmpty ? nil : Link.Agent.Timeline(order: order, items: items, hasOlder: hasOlder) }
        guard !changed.isEmpty || order != watch.order || hasOlder != watch.hasOlder else { return nil }
        return Link.Agent.Timeline(order: order, items: changed, hasOlder: hasOlder)
    }

    /// The transcript of the tab's agent session, when Pigeon may read it.
    static func transcript(of id: String) -> TranscriptSource? {
        guard let (_, tab) = MobileTabFeed.owner(of: id) else { return nil }
        return AgentSessions.shared.sessions[tab.surfaceView.agentSurfaceID]?.transcript
    }

    static func session(tab id: String) -> (Link.Agent.Status, [Link.Agent.Exchange]) {
        guard let (_, tab) = MobileTabFeed.owner(of: id) else { return (Link.Agent.Status(), []) }
        let surfaceID = tab.surfaceView.agentSurfaceID
        let sessions = AgentSessions.shared
        guard let record = sessions.sessions[surfaceID] else { return (Link.Agent.Status(), []) }
        let state = sessions.state(of: surfaceID, isBusy: tab.isBusy)
        let now = Date()
        var workingFor: Double?
        if record.active, tab.isBusy, let last = record.exchanges.last, last.finishedAt == nil {
            workingFor = max(0, now.timeIntervalSince(last.startedAt))
        }
        let status = Link.Agent.Status(
            source: record.source,
            state: state.flatMap { Link.Agent.State(rawValue: $0.rawValue) },
            attention: record.attention.map(VisibleText.oneLine),
            workingFor: workingFor,
            requests: PermissionBroker.shared.requests(for: surfaceID).map(wire))
        let exchanges = record.exchanges.map { exchange in
            Link.Agent.Exchange(
                id: exchange.id, prompt: exchange.prompt, reply: exchange.reply,
                duration: exchange.finishedAt.map { $0.timeIntervalSince(exchange.startedAt) },
                finished: exchange.finishedAt != nil)
        }
        return (status, exchanges)
    }

    /// A pending request as the phone shows it. Every string the approver
    /// reads is made visible here (Request.input already is); nothing is
    /// shortened.
    static func wire(_ request: PermissionBroker.Request) -> Link.Agent.Request {
        var shown = Link.Agent.Request(
            id: request.id, tool: request.tool, kind: .tool, description: request.description,
            input: request.input, allowIgnored: request.allowIsIgnored)
        switch request.kind {
        case .tool:
            break
        case .questions(let form):
            shown.kind = .questions
            shown.questions = form.questions.map(Self.wire)
        case .plan(let plan):
            shown.kind = .plan
            shown.plan = Link.Agent.Plan(
                markdown: plan.markdown.map(VisibleText.visible),
                filePath: plan.filePath.map(VisibleText.oneLine),
                allowedPrompts: plan.allowedPrompts.map(VisibleText.visible))
        }
        return shown
    }

    private static func wire(_ question: QuestionForm.Question) -> Link.Agent.Question {
        let input: Link.Agent.Input
        switch question.input {
        case .choice(let options, let multiSelect):
            input = .choice(options: options.map { option in
                Link.Agent.Option(
                    label: VisibleText.oneLine(option.label),
                    description: option.description.map(VisibleText.oneLine),
                    preview: option.preview.map(VisibleText.visible),
                    notes: option.notes.map(VisibleText.oneLine))
            }, multiSelect: multiSelect)
        case .text(let placeholder):
            input = .text(placeholder: placeholder.map(VisibleText.oneLine))
        case .number(let range):
            input = .number(min: range.min, max: range.max, step: range.step,
                            initial: range.initial, unit: range.unit.map(VisibleText.oneLine))
        }
        return Link.Agent.Question(
            text: VisibleText.visible(question.text),
            header: question.header.map(VisibleText.oneLine),
            notes: question.notes.map(VisibleText.oneLine),
            input: input)
    }

    // MARK: Actions

    /// Do what the phone asked; nil when done, else why not (shown on the
    /// phone as is).
    static func perform(_ action: Link.Agent.Action) async -> String? {
        switch action {
        case .send(let id, let text):
            guard let (_, tab) = MobileTabFeed.owner(of: id) else { return "The tab is gone." }
            switch await AgentActions.send(text, to: tab) {
            case .success: return nil
            case .failure(let refusal): return describe(refusal)
            }
        case .interrupt(let id):
            guard let (_, tab) = MobileTabFeed.owner(of: id) else { return "The tab is gone." }
            switch await AgentActions.interrupt(tab) {
            case .success: return nil
            case .failure(let refusal): return describe(refusal)
            }
        case .decide(let id, let decision):
            let resolved: PermissionBroker.Decision
            switch decision {
            case .allow:
                resolved = .allow
            case .deny(let reason):
                let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                resolved = .deny(reason: trimmed.isEmpty ? nil : trimmed)
            case .answer(let picks):
                guard let request = PermissionBroker.shared.request(id: id) else {
                    return describe(.noSuchRequest(id))
                }
                guard case .questions(let form) = request.kind else {
                    return "This isn't a question; allow or deny it."
                }
                let local = picks.map {
                    QuestionForm.Pick(options: Set($0.options), custom: $0.custom, useCustom: $0.useCustom)
                }
                guard let answers = form.answers(local) else { return "Answer every question first." }
                resolved = .answer(answers)
            }
            switch AgentActions.decide(id, resolved, by: .phone) {
            case .success: return nil
            case .failure(let refusal): return describe(refusal)
            }
        }
    }

    static func describe(_ refusal: AgentActions.Refusal) -> String {
        switch refusal {
        case .noAgent:
            return "No coding agent is running in this tab."
        case .agentNotInForeground:
            return "The agent isn't the program in front in this terminal (it may have exited). "
                + "Look in the terminal view."
        case .awaitingApproval(let request):
            switch request.kind {
            case .tool: return "The agent is waiting for an approval; answer it first."
            case .questions: return "The agent asked a question; answer it first."
            case .plan: return "The agent is waiting for its plan to be reviewed; answer it first."
            }
        case .needsInput(let attention):
            return "The agent is waiting on its own prompt (\(VisibleText.oneLine(attention))). "
                + "Answer it in the terminal view."
        case .emptyMessage:
            return "The message is empty."
        case .controlCharacter(let scalar):
            return "The message contains a control character (U+\(String(format: "%04X", scalar.value)))."
        case .tooLong(let limit):
            return "The message is too long (\(limit) characters at most)."
        case .leftForegroundWhileSending:
            return "The agent left the foreground while the message was typed; Enter was not pressed."
        }
    }

    static func describe(_ refusal: AgentActions.DecisionRefusal) -> String {
        switch refusal {
        case .noSuchRequest: return "It was already answered or withdrawn."
        case .notApplicable(let problem): return problem
        case .answeredMeanwhile: return "It was answered meanwhile."
        }
    }
}
