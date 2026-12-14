import PigeonLink
import PigeonText
import SwiftUI

/// The protocol's agent types (SwiftUI has a `Link` of its own).
typealias LinkAgent = PigeonLink.Link.Agent

/// A coding agent's tab as a conversation, what it is doing, the
/// approvals, questions and plans it waits for, and a message box. The
/// conversation is the agent's timeline when the Mac reads its transcript
/// (Claude Code: prompts, text, tools with their output, …); otherwise the
/// prompts and final replies the hooks report, with everything in between
/// in the terminal view (`showTerminal`).
struct AgentChatView: View {
    @ObservedObject var chat: AgentChatModel
    let showTerminal: () -> Void

    private var status: LinkAgent.Status { chat.view.status }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if chat.view.exchanges.isEmpty && chat.view.timeline.isEmpty && chat.outbox.isEmpty {
                            Text(status.source == nil
                                 ? "No coding agent has reported from this tab yet."
                                 : "No messages yet. Messages sent from now on show up here.")
                                .font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        }
                        if chat.view.timeline.isEmpty {
                            ForEach(chat.view.exchanges) { exchange in
                                ExchangeView(exchange: exchange,
                                             current: exchange.id == chat.view.exchanges.last?.id
                                                 && status.state != .idle && status.state != .ended)
                            }
                        } else {
                            if chat.view.timelineHasOlder {
                                Text("Earlier in this session: see the terminal.")
                                    .font(.caption).foregroundStyle(.tertiary)
                                    .frame(maxWidth: .infinity)
                            }
                            ForEach(TimelineRow.rows(chat.view.timeline)) { row in
                                TimelineRowView(row: row, live: status.state == .working
                                                    || status.state == .awaitingApproval
                                                    || status.state == .needsInput,
                                                chat: chat)
                            }
                        }
                        ForEach(chat.outbox) { outgoing in
                            PromptBubble(text: outgoing.text, note: outgoing.delivered
                                         ? (status.state == .working ? "Queued until the current turn ends" : "Sent")
                                         : "Sending…")
                        }
                        AgentStatusRow(chat: chat, showTerminal: showTerminal)
                        ForEach(status.requests) { request in
                            RequestCard(request: request, chat: chat)
                        }
                        Color.clear.frame(height: 1).id(Self.bottom)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                .onChange(of: chat.view) { withAnimation { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
                .onChange(of: chat.outbox) { withAnimation { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
            }
            Divider()
            Composer(chat: chat)
        }
        .background(Color(.systemBackground))
    }

    private static let bottom = "bottom"
}

// MARK: - Conversation

private struct ExchangeView: View {
    let exchange: LinkAgent.Exchange
    /// The turn still running (its reply comes later).
    let current: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let prompt = exchange.prompt {
                PromptBubble(text: prompt, note: nil)
            }
            if let reply = exchange.reply {
                MarkdownDocument(markdown: reply, size: 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let duration = exchange.duration, duration >= 1 {
                    Text("Took \(Elapsed.text(duration))").font(.caption2).foregroundStyle(.tertiary)
                }
            } else if exchange.finished, !current {
                Text("Finished without a reply.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

struct PromptBubble: View {
    let text: String
    let note: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(text)
                .font(.body)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(note == nil ? 0.9 : 0.55),
                            in: RoundedRectangle(cornerRadius: 16))
                .foregroundStyle(.white)
            if let note {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
    }
}

enum Elapsed {
    static func text(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return String(format: "%d:%02d", minutes, total % 60) }
        return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, total % 60)
    }
}

/// Working (with the time it has run), waiting on the terminal, ended.
private struct AgentStatusRow: View {
    @ObservedObject var chat: AgentChatModel
    let showTerminal: () -> Void

    var body: some View {
        let status = chat.view.status
        if let attention = status.attention {
            VStack(alignment: .leading, spacing: 8) {
                Label("Waiting for you in the terminal", systemImage: "exclamationmark.bubble.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                Text(attention).font(.callout)
                Button("Open Terminal", systemImage: "terminal", action: showTerminal)
                    .buttonStyle(.bordered)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        } else if status.state == .working {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("Working" + (chat.view.workingFor(at: context.date).map { " · " + Elapsed.text($0) } ?? ""))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        } else if status.state == .ended {
            Text("The agent's session ended.").font(.callout).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Composer

private struct Composer: View {
    @ObservedObject var chat: AgentChatModel
    @FocusState private var focused: Bool

    var body: some View {
        let problem = chat.composeProblem
        VStack(alignment: .leading, spacing: 6) {
            if let error = chat.error {
                Text(error).font(.footnote).foregroundStyle(.red)
            } else if let problem, chat.view.status.source != nil {
                Text(problem).font(.footnote).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: $chat.draft, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focused)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                    .disabled(problem != nil)
                if chat.canInterrupt {
                    Button {
                        chat.interrupt()
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 30))
                    }
                    .tint(.red)
                    .accessibilityLabel("Interrupt")
                }
                Button {
                    chat.send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                }
                .disabled(problem != nil || chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - Requests

private struct RequestCard: View {
    let request: LinkAgent.Request
    @ObservedObject var chat: AgentChatModel

    var body: some View {
        Group {
            switch request.kind {
            case .questions where request.questions != nil:
                QuestionsCard(request: request, questions: request.questions!, chat: chat)
            case .plan where request.plan != nil:
                PlanCard(request: request, plan: request.plan!, chat: chat)
            default:
                ToolCard(request: request, chat: chat)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Self.tint(request.kind).opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Self.tint(request.kind).opacity(0.35)))
        .disabled(chat.deciding.contains(request.id))
    }

    static func tint(_ kind: LinkAgent.Request.Kind) -> Color {
        switch kind {
        case .tool: return .orange
        case .questions: return .blue
        case .plan: return .purple
        }
    }
}

/// A tool approval: everything the tool would run with, in full — the
/// card grows with it; the chat scrolls.
private struct ToolCard: View {
    let request: LinkAgent.Request
    @ObservedObject var chat: AgentChatModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Allow \(request.tool)?", systemImage: "hand.raised.fill")
                .font(.headline).foregroundStyle(.orange)
            if let description = request.description {
                Text(description).font(.subheadline)
            }
            if !request.input.isEmpty {
                Text(request.input)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
            if request.allowIgnored {
                Text("Pigeon can't show this \(request.tool) as a form, and a plain Allow would be ignored. "
                     + "Answer it in the terminal, or deny it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Button("Deny", role: .destructive) {
                    Task { await chat.decide(request.id, .deny(reason: nil)) }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Allow") {
                    Task { await chat.decide(request.id, .allow) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(request.allowIgnored)
            }
        }
    }
}

/// Claude Code's questions: pick options (or write your own answer) for
/// every question, then submit.
private struct QuestionsCard: View {
    let request: LinkAgent.Request
    let questions: [LinkAgent.Question]
    @ObservedObject var chat: AgentChatModel
    @State private var picks: [LinkAgent.Pick]

    init(request: LinkAgent.Request, questions: [LinkAgent.Question], chat: AgentChatModel) {
        self.request = request
        self.questions = questions
        self.chat = chat
        _picks = State(initialValue: questions.map(QuestionPicks.initial))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(questions.count == 1 ? "Question" : "\(questions.count) questions",
                  systemImage: "questionmark.bubble.fill")
                .font(.headline).foregroundStyle(.blue)
            ForEach(questions.indices, id: \.self) { index in
                QuestionView(question: questions[index], pick: $picks[index])
            }
            HStack {
                Button("Decline", role: .destructive) {
                    Task { await chat.decide(request.id, .deny(reason: nil)) }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Submit") {
                    Task { await chat.decide(request.id, .answer(picks)) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!QuestionPicks.complete(questions, picks))
            }
        }
    }
}

/// What counts as answered, as the Mac reads picks (QuestionForm.answer).
enum QuestionPicks {
    static func initial(_ question: LinkAgent.Question) -> LinkAgent.Pick {
        if case .number(_, _, _, let initial?, _) = question.input {
            return LinkAgent.Pick(custom: format(initial))
        }
        return LinkAgent.Pick()
    }

    static func answered(_ question: LinkAgent.Question, _ pick: LinkAgent.Pick) -> Bool {
        let typed = pick.custom.trimmingCharacters(in: .whitespacesAndNewlines)
        switch question.input {
        case .choice(_, let multiSelect):
            if !multiSelect { return pick.useCustom ? !typed.isEmpty : pick.options.count == 1 }
            return !pick.options.isEmpty || (pick.useCustom && !typed.isEmpty)
        case .text:
            return !typed.isEmpty
        case .number(let min, let max, _, _, _):
            guard let value = Double(typed) else { return false }
            return value >= min && value <= max
        }
    }

    static func complete(_ questions: [LinkAgent.Question], _ picks: [LinkAgent.Pick]) -> Bool {
        picks.count == questions.count && zip(questions, picks).allSatisfy(answered)
    }

    static func format(_ value: Double) -> String {
        if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }
}

private struct QuestionView: View {
    let question: LinkAgent.Question
    @Binding var pick: LinkAgent.Pick

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let header = question.header {
                Text(header).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text(question.text).font(.body.weight(.medium))
            ForEach(question.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            switch question.input {
            case .choice(let options, let multiSelect):
                ForEach(options.indices, id: \.self) { index in
                    OptionRow(option: options[index], multiSelect: multiSelect,
                              selected: pick.options.contains(index)) {
                        toggle(index, multiSelect: multiSelect)
                    }
                }
                TextField(multiSelect ? "Something else…" : "Other answer…", text: Binding(
                    get: { pick.custom },
                    set: { text in
                        pick.custom = text
                        let typed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        pick.useCustom = typed
                        if typed, !multiSelect { pick.options = [] }
                    }), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
            case .text(let placeholder):
                TextField(placeholder ?? "Answer", text: $pick.custom, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
            case .number(let min, let max, _, _, let unit):
                TextField("\(QuestionPicks.format(min))–\(QuestionPicks.format(max))\(unit.map { " " + $0 } ?? "")",
                          text: $pick.custom)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }

    private func toggle(_ index: Int, multiSelect: Bool) {
        if multiSelect {
            if let at = pick.options.firstIndex(of: index) { pick.options.remove(at: at) } else { pick.options.append(index) }
        } else {
            pick.options = [index]
            pick.useCustom = false
            pick.custom = ""
        }
    }
}

private struct OptionRow: View {
    let option: LinkAgent.Option
    let multiSelect: Bool
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: selected
                      ? (multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                      : (multiSelect ? "square" : "circle"))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.label).foregroundStyle(.primary)
                    if let description = option.description {
                        Text(description).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(option.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                    if let preview = option.preview {
                        Text(preview)
                            .font(.system(.caption, design: .monospaced))
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Claude Code asks to leave plan mode with this plan: approve it, or
/// send it back with what to change.
private struct PlanCard: View {
    let request: LinkAgent.Request
    let plan: LinkAgent.Plan
    @ObservedObject var chat: AgentChatModel
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Plan", systemImage: "list.bullet.clipboard.fill")
                .font(.headline).foregroundStyle(.purple)
            if let markdown = plan.markdown {
                MarkdownDocument(markdown: markdown, size: 15)
            } else {
                Text("Claude Code sent no plan text.").font(.callout).foregroundStyle(.secondary)
            }
            if let path = plan.filePath {
                Text("Plan file: \(path)").font(.caption).foregroundStyle(.secondary)
            }
            if let prompts = plan.allowedPrompts {
                Text("allowedPrompts (deprecated; Claude Code says it ignores them):")
                    .font(.caption).foregroundStyle(.secondary)
                Text(prompts).font(.system(.caption, design: .monospaced))
            }
            TextField("What to change (to keep planning)", text: $feedback, axis: .vertical)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Keep Planning") {
                    Task { await chat.decide(request.id, .deny(reason: feedback)) }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Approve Plan") {
                    Task { await chat.decide(request.id, .allow) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(request.allowIgnored)
            }
        }
    }
}
