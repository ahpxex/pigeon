import PigeonText
import SwiftUI

/// Claude Code's AskUserQuestion, as a form: each question with its
/// options (one, or several for multi-select), an "Other" answer in the
/// user's own words, and Submit once every question is answered. The
/// answers go back through the PermissionRequest hook (QuestionForm).
struct QuestionCard: View {
    let request: PermissionBroker.Request
    let form: QuestionForm
    let more: Int
    @ObservedObject private var broker = PermissionBroker.shared
    @State private var picks: [QuestionForm.Pick]
    @FocusState private var focusedField: Int?
    /// A text field here had the keyboard: give it back to the terminal
    /// when the card goes away, however it is answered.
    @State private var tookFocus = false

    init(request: PermissionBroker.Request, form: QuestionForm, more: Int) {
        self.request = request
        self.form = form
        self.more = more
        _picks = State(initialValue: form.questions.indices.map(form.initialPick))
    }

    private var answers: [String: String]? { form.answers(picks) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ApprovalHeader(
                kind: request.kind, symbol: "questionmark.bubble.fill",
                title: "\(ApprovalStyle.agentName(request.source)) asks "
                    + (form.questions.count == 1 ? "a question" : "\(form.questions.count) questions"),
                more: more)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(form.notes.enumerated()), id: \.offset) { _, note in
                        Text(VisibleText.visible(note))
                            .font(.system(size: 12, weight: .medium))
                    }
                    ForEach(form.questions.indices, id: \.self) { index in
                        QuestionView(
                            question: form.questions[index], index: index,
                            pick: $picks[index], focusedField: $focusedField,
                            submit: submit)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Answer in Terminal") {
                    broker.resolve(id: request.id, decision: .release, by: .pigeon)
                }
                .help("Hand the questions back to the agent's own prompt")
                .driverFrame("approval.release")
                Spacer()
                ApprovalID(request: request, help: "Remote: pigeon answer \(request.id) …")
                Button("Submit") { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(answers == nil)
                    .help(answers == nil ? "Answer every question first" : "Send these answers")
                    .driverFrame("approval.submit")
            }
            .controlSize(.small)
        }
        .onChange(of: focusedField) { field in
            if field != nil { tookFocus = true }
        }
        .onDisappear {
            if tookFocus { ApprovalStyle.refocusTerminal(surfaceID: request.surfaceID) }
        }
    }

    private func submit() {
        guard let answers else { return }
        broker.resolve(id: request.id, decision: .answer(answers), by: .pigeon)
    }
}

/// One question: header chip, text, and its input.
private struct QuestionView: View {
    let question: QuestionForm.Question
    let index: Int
    @Binding var pick: QuestionForm.Pick
    var focusedField: FocusState<Int?>.Binding
    let submit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let header = question.header {
                    Text(VisibleText.oneLine(header))
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.blue.opacity(0.15)))
                }
                Text(VisibleText.visible(question.text))
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            ForEach(Array(question.notes.enumerated()), id: \.offset) { _, note in
                Text(VisibleText.visible(note))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            switch question.input {
            case .choice(let options, let multiSelect):
                choice(options, multiSelect: multiSelect)
            case .text(let placeholder):
                field(placeholder.map(VisibleText.oneLine) ?? "Your answer")
            case .number(let range):
                HStack(spacing: 6) {
                    field(QuestionForm.format(range.min) + "–" + QuestionForm.format(range.max))
                        .frame(maxWidth: 160)
                    if let unit = range.unit {
                        Text(VisibleText.oneLine(unit)).foregroundStyle(.secondary)
                    }
                    Text("from \(QuestionForm.format(range.min)) to \(QuestionForm.format(range.max))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func choice(_ options: [QuestionForm.Option], multiSelect: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(options.indices, id: \.self) { number in
                let option = options[number]
                OptionRow(
                    selected: pick.options.contains(number), multiSelect: multiSelect,
                    label: VisibleText.oneLine(option.label),
                    detail: ([option.description].compactMap { $0 } + option.notes)
                        .map(VisibleText.visible).joined(separator: "\n")
                ) {
                    if multiSelect {
                        if pick.options.contains(number) { pick.options.remove(number) }
                        else { pick.options.insert(number) }
                    } else {
                        pick.options = [number]
                        pick.useCustom = false
                    }
                }
                .driverFrame("approval.q\(index).option\(number)")
            }
            HStack(spacing: 8) {
                Button {
                    if multiSelect {
                        pick.useCustom.toggle()
                    } else {
                        pick.useCustom = true
                        pick.options = []
                    }
                    if pick.useCustom { focusedField.wrappedValue = index }
                } label: {
                    Indicator(selected: pick.useCustom, multiSelect: multiSelect)
                }
                .buttonStyle(.plain)
                .driverFrame("approval.q\(index).other")
                field("Other — your own answer")
            }
            .padding(.leading, 6)
            if multiSelect {
                Text("Choose any number of options.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else if let picked = pick.options.first, !pick.useCustom,
                      let preview = options[picked].preview {
                // Previews compare single-select options; shown for the
                // picked one, in full.
                ScrollView {
                    Text(VisibleText.visible(preview))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 200)
                .fixedSize(horizontal: false, vertical: true)
                .background(RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.06)))
            }
        }
    }

    /// The typed answer: "Other" for a choice, the answer for text and
    /// number questions. Typing into "Other" picks it.
    private func field(_ prompt: String) -> some View {
        TextField(prompt, text: $pick.custom)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .focused(focusedField, equals: index)
            .driverFrame("approval.q\(index).field")
            .onChange(of: pick.custom) { text in
                guard case .choice(_, let multiSelect) = question.input else { return }
                let typed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if typed {
                    pick.useCustom = true
                    if !multiSelect { pick.options = [] }
                } else if !multiSelect {
                    pick.useCustom = false
                }
            }
            .onSubmit(submit)
    }
}

private struct OptionRow: View {
    let selected: Bool
    let multiSelect: Bool
    let label: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Indicator(selected: selected, multiSelect: multiSelect)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.blue.opacity(0.12) : Color.clear))
        }
        .buttonStyle(.plain)
    }
}

private struct Indicator: View {
    let selected: Bool
    let multiSelect: Bool

    var body: some View {
        Image(systemName: multiSelect
              ? (selected ? "checkmark.square.fill" : "square")
              : (selected ? "largecircle.fill.circle" : "circle"))
            .foregroundStyle(selected ? Color.blue : Color.secondary)
            .font(.system(size: 13))
    }
}
