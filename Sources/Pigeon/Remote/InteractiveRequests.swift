import Foundation
import PigeonText

// Claude Code tools whose permission request *is* the user interaction:
// AskUserQuestion (multiple-choice questions) and ExitPlanMode (approve a
// plan). A PermissionRequest hook answers them with "allow" plus an
// `updatedInput` that carries the answer; a bare "allow" is ignored and
// Claude Code shows its own dialog instead (verified 2026-12-13, Claude
// Code 2.1.346: answers keyed by question text are accepted, multi-select
// labels joined with ", ", free text in place of a label is read as the
// user's own answer; ExitPlanMode is approved by echoing its input).
//
// Parsing is strict on purpose: anything this version doesn't understand
// (an unknown question kind, a non-string field) returns nil, and the
// request is shown the generic way — every field, in full — with no way
// to answer it from Pigeon except handing it back to the terminal.

/// An AskUserQuestion call as a form Pigeon can show and answer.
struct QuestionForm: Equatable, Sendable {
    struct Option: Equatable, Sendable {
        let label: String
        let description: String?
        /// Mockup/code shown for comparison when the option is picked.
        let preview: String?
        /// String fields this version doesn't know, shown as given.
        let notes: [String]
    }

    struct NumberRange: Equatable, Sendable {
        let min: Double
        let max: Double
        let step: Double?
        let initial: Double?
        let unit: String?
    }

    enum Input: Equatable, Sendable {
        case choice(options: [Option], multiSelect: Bool)
        case text(placeholder: String?)
        case number(NumberRange)
    }

    struct Question: Equatable, Sendable {
        /// Exactly as sent: the key its answer is filed under.
        let text: String
        let header: String?
        let input: Input
        let notes: [String]
    }

    /// One question's choices as the banner collects them.
    struct Pick: Equatable, Sendable {
        var options: Set<Int> = []
        /// Typed answer: "Other" for a choice, the answer itself for a
        /// text or number question.
        var custom = ""
        /// Choice questions: the typed answer is (part of) the answer.
        var useCustom = false
    }

    let questions: [Question]
    /// Top-level string fields besides the questions (e.g. a heading).
    let notes: [String]
    /// The tool input exactly as received. updatedInput replaces the whole
    /// input, so it is echoed back untouched with the answers added
    /// (Claude Code's binary also carries messages about refusing changed
    /// questions — inferred from its strings, not tried).
    let toolInput: Data

    // MARK: Parsing

    static func parse(_ toolInput: [String: Any]) -> QuestionForm? {
        guard let rawQuestions = toolInput["questions"] as? [Any], !rawQuestions.isEmpty,
              JSONSerialization.isValidJSONObject(toolInput),
              let data = try? JSONSerialization.data(withJSONObject: toolInput, options: [.sortedKeys])
        else { return nil }
        // `metadata` is analytics ("not displayed to the user"). Anything
        // else must be text we can show; `answers`/`annotations` from the
        // model would be a pre-filled answer — not something to sign off
        // on blindly, so those fall back too.
        var notes: [String] = []
        for key in toolInput.keys.sorted() where key != "questions" && key != "metadata" {
            guard let note = toolInput[key] as? String else { return nil }
            notes.append(note)
        }
        var questions: [Question] = []
        for raw in rawQuestions {
            guard let question = parseQuestion(raw) else { return nil }
            questions.append(question)
        }
        guard Set(questions.map(\.text)).count == questions.count else { return nil }
        return QuestionForm(questions: questions, notes: notes, toolInput: data)
    }

    private static let choiceKeys: Set<String> = ["question", "header", "kind", "options", "multiSelect"]
    private static let textKeys: Set<String> = ["question", "header", "kind", "placeholder"]
    private static let numberKeys: Set<String> = [
        "question", "header", "kind", "min", "max", "step", "defaultValue", "unit",
    ]

    private static func parseQuestion(_ raw: Any) -> Question? {
        guard let fields = raw as? [String: Any],
              let text = fields["question"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        guard let header = optionalString(fields["header"]),
              let kind = optionalString(fields["kind"])
        else { return nil }
        let input: Input
        let known: Set<String>
        switch kind ?? "choice" {
        case "choice":
            known = choiceKeys
            guard let rawOptions = fields["options"] as? [Any], !rawOptions.isEmpty,
                  let multiSelect = optionalBool(fields["multiSelect"])
            else { return nil }
            var options: [Option] = []
            for rawOption in rawOptions {
                guard let option = parseOption(rawOption) else { return nil }
                options.append(option)
            }
            guard Set(options.map(\.label)).count == options.count else { return nil }
            input = .choice(options: options, multiSelect: multiSelect ?? false)
        case "text":
            known = textKeys
            guard let placeholder = optionalString(fields["placeholder"]) else { return nil }
            input = .text(placeholder: placeholder)
        case "number":
            known = numberKeys
            guard let min = number(fields["min"]), let max = number(fields["max"]), min < max,
                  let step = optionalNumber(fields["step"]),
                  let initial = optionalNumber(fields["defaultValue"]),
                  let unit = optionalString(fields["unit"])
            else { return nil }
            if let initial, initial < min || initial > max { return nil }
            input = .number(NumberRange(min: min, max: max, step: step, initial: initial, unit: unit))
        default:
            return nil
        }
        guard let notes = notes(fields, except: known) else { return nil }
        return Question(text: text, header: header, input: input, notes: notes)
    }

    private static func parseOption(_ raw: Any) -> Option? {
        guard let fields = raw as? [String: Any],
              let label = fields["label"] as? String,
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let description = optionalString(fields["description"]),
              let preview = optionalString(fields["preview"]),
              let notes = notes(fields, except: ["label", "description", "preview"])
        else { return nil }
        return Option(label: label, description: description, preview: preview, notes: notes)
    }

    /// Unknown fields as text to show (by key order); nil when one of them
    /// isn't a string (or null), i.e. can't be shown faithfully.
    private static func notes(_ fields: [String: Any], except known: Set<String>) -> [String]? {
        var notes: [String] = []
        for key in fields.keys.sorted() where !known.contains(key) {
            let value = fields[key]!
            if value is NSNull { continue }
            guard let string = value as? String else { return nil }
            if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { notes.append(string) }
        }
        return notes
    }

    /// .some(nil) when absent or null, nil when present with another type.
    private static func optionalString(_ value: Any?) -> String?? {
        guard let value, !(value is NSNull) else { return .some(nil) }
        guard let string = value as? String else { return nil }
        return .some(string)
    }

    private static func optionalBool(_ value: Any?) -> Bool?? {
        guard let value, !(value is NSNull) else { return .some(nil) }
        guard isBoolean(value), let bool = value as? Bool else { return nil }
        return .some(bool)
    }

    private static func optionalNumber(_ value: Any?) -> Double?? {
        guard let value, !(value is NSNull) else { return .some(nil) }
        guard let number = number(value) else { return nil }
        return .some(number)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let value, !isBoolean(value), let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    /// JSON true/false arrive as NSNumber too; tell them apart.
    private static func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    // MARK: Answering

    /// The banner's starting state for question `index`.
    func initialPick(_ index: Int) -> Pick {
        if case .number(let range) = questions[index].input, let initial = range.initial {
            return Pick(custom: Self.format(initial))
        }
        return Pick()
    }

    /// The answer `pick` gives question `index`; nil while it doesn't
    /// answer it (nothing picked, empty text, a number out of range).
    func answer(_ index: Int, _ pick: Pick) -> String? {
        let typed = pick.custom.trimmingCharacters(in: .whitespacesAndNewlines)
        switch questions[index].input {
        case .choice(let options, let multiSelect):
            let labels = options.indices.filter(pick.options.contains).map { options[$0].label }
            if !multiSelect {
                if pick.useCustom { return typed.isEmpty ? nil : typed }
                return labels.count == 1 ? labels[0] : nil
            }
            let parts = labels + (pick.useCustom && !typed.isEmpty ? [typed] : [])
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        case .text:
            return typed.isEmpty ? nil : typed
        case .number(let range):
            guard let value = Double(typed), value >= range.min, value <= range.max else { return nil }
            return Self.format(value)
        }
    }

    /// Every question's answer keyed by its text, or nil while any is
    /// unanswered.
    func answers(_ picks: [Pick]) -> [String: String]? {
        guard picks.count == questions.count else { return nil }
        var answers: [String: String] = [:]
        for index in questions.indices {
            guard let answer = answer(index, picks[index]) else { return nil }
            answers[questions[index].text] = answer
        }
        return answers
    }

    /// Why `answers` can't be sent, or nil when it answers every question.
    func problem(with answers: [String: String]) -> String? {
        let expected = Set(questions.map(\.text))
        if let extra = answers.keys.first(where: { !expected.contains($0) }) {
            return "there is no question \"\(VisibleText.oneLine(extra))\""
        }
        for (index, question) in questions.enumerated() {
            guard let answer = answers[question.text],
                  !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return "question \(index + 1) has no answer" }
            if case .number(let range) = question.input {
                guard let value = Double(answer), value >= range.min, value <= range.max else {
                    return "question \(index + 1) needs a number from \(Self.format(range.min)) "
                        + "to \(Self.format(range.max))"
                }
            }
        }
        return nil
    }

    struct AnswerProblem: Error, Equatable {
        let message: String
    }

    /// Answers given on the command line, one argument per question in
    /// order. For a choice: an option's exact label, its number ("2"),
    /// numbers for several ("1,3", multi-select only), or anything else as
    /// the user's own answer.
    func answers(fromArguments arguments: [String]) throws(AnswerProblem) -> [String: String] {
        guard arguments.count == questions.count else {
            throw AnswerProblem(message: "\(questions.count) question\(questions.count == 1 ? "" : "s") "
                + "need\(questions.count == 1 ? "s" : "") \(questions.count) answer\(questions.count == 1 ? "" : "s") "
                + "(one argument each, quoted), got \(arguments.count)")
        }
        var answers: [String: String] = [:]
        for (index, question) in questions.enumerated() {
            let argument = arguments[index]
            let typed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typed.isEmpty else {
                throw AnswerProblem(message: "the answer to question \(index + 1) is empty")
            }
            switch question.input {
            case .choice(let options, let multiSelect):
                if let option = options.first(where: { $0.label == argument || $0.label == typed }) {
                    answers[question.text] = option.label
                } else if let numbers = Self.optionNumbers(typed) {
                    guard numbers.allSatisfy({ (1...options.count).contains($0) }) else {
                        throw AnswerProblem(message: "question \(index + 1) has options 1–\(options.count)")
                    }
                    guard multiSelect || numbers.count == 1 else {
                        throw AnswerProblem(message: "question \(index + 1) takes one option, not several")
                    }
                    var seen = Set<Int>()
                    let picked = numbers.filter { seen.insert($0).inserted }
                    answers[question.text] = picked.map { options[$0 - 1].label }.joined(separator: ", ")
                } else {
                    answers[question.text] = typed
                }
            case .text:
                answers[question.text] = typed
            case .number(let range):
                guard let value = Double(typed), value >= range.min, value <= range.max else {
                    throw AnswerProblem(message: "question \(index + 1) needs a number from "
                        + "\(Self.format(range.min)) to \(Self.format(range.max))")
                }
                answers[question.text] = Self.format(value)
            }
        }
        return answers
    }

    /// "2" or "1, 3" → [2] / [1, 3]; nil when it isn't a number list.
    private static func optionNumbers(_ text: String) -> [Int]? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) })
        else { return nil }
        return parts.compactMap { Int($0) }
    }

    /// The tool input to send back: the original, plus the answers.
    func updatedInput(answers: [String: String]) -> [String: Any] {
        var input = (try? JSONSerialization.jsonObject(with: toolInput)) as? [String: Any] ?? [:]
        input["answers"] = answers
        return input
    }

    static func format(_ value: Double) -> String {
        if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }

    // MARK: Text

    /// "Which color? (+1 more question)" — one line, for event feeds.
    var headline: String {
        let first = VisibleText.oneLine(questions[0].text)
        let more = questions.count - 1
        return more == 0 ? first : "\(first) (+\(more) more question\(more == 1 ? "" : "s"))"
    }

    /// The whole form as plain text, every field shown and made visible:
    /// what `pigeon approvals` prints and what the bot reads.
    var text: String {
        var lines: [String] = notes.map(VisibleText.visible)
        for (index, question) in questions.enumerated() {
            if !lines.isEmpty { lines.append("") }
            let header = question.header.map { "[\(VisibleText.oneLine($0))] " } ?? ""
            lines.append("\(index + 1). \(header)\(VisibleText.visible(question.text))")
            lines += question.notes.map { "   " + VisibleText.oneLine($0) }
            switch question.input {
            case .choice(let options, let multiSelect):
                for (number, option) in options.enumerated() {
                    let description = option.description.map { " — " + VisibleText.oneLine($0) } ?? ""
                    lines.append("   \(number + 1)) \(VisibleText.oneLine(option.label))\(description)")
                    lines += option.notes.map { "      " + VisibleText.oneLine($0) }
                    if let preview = option.preview {
                        lines.append("      preview:")
                        lines += VisibleText.visible(preview).components(separatedBy: "\n").map { "      ┆ " + $0 }
                    }
                }
                lines.append(multiSelect
                    ? "   → one or more options (e.g. 1,3), or an answer in your own words"
                    : "   → one option, or an answer in your own words")
            case .text(let placeholder):
                lines.append("   → free text" + (placeholder.map { " (e.g. \(VisibleText.oneLine($0)))" } ?? ""))
            case .number(let range):
                let unit = range.unit.map { " " + VisibleText.oneLine($0) } ?? ""
                lines.append("   → a number from \(Self.format(range.min)) to \(Self.format(range.max))\(unit)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// An ExitPlanMode call: Claude Code asks to leave plan mode with this
/// plan. Claude Code injects the plan file's Markdown and path into the
/// input; both are absent when the model wrote no plan file.
struct PlanReview: Equatable, Sendable {
    let markdown: String?
    let filePath: String?
    /// `allowedPrompts` as given (pretty JSON), when non-empty. Claude Code
    /// documents it as deprecated and ignored, but it is part of what gets
    /// echoed back on approval, so it is shown rather than skipped.
    let allowedPrompts: String?
    /// Echoed back as updatedInput to approve.
    let toolInput: Data

    static func parse(_ toolInput: [String: Any]) -> PlanReview? {
        guard JSONSerialization.isValidJSONObject(toolInput),
              let data = try? JSONSerialization.data(withJSONObject: toolInput, options: [.sortedKeys])
        else { return nil }
        var markdown: String?
        var filePath: String?
        var allowedPrompts: String?
        for (key, value) in toolInput {
            switch key {
            case "plan":
                guard let string = value as? String else { return nil }
                markdown = string
            case "planFilePath":
                guard let string = value as? String else { return nil }
                filePath = string
            case "allowedPrompts":
                if value is NSNull { continue }
                if let list = value as? [Any], list.isEmpty { continue }
                guard JSONSerialization.isValidJSONObject([value]),
                      let pretty = try? JSONSerialization.data(
                          withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
                      let text = String(data: pretty, encoding: .utf8)
                else { return nil }
                allowedPrompts = text
            default:
                return nil
            }
        }
        if markdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { markdown = nil }
        return PlanReview(markdown: markdown, filePath: filePath, allowedPrompts: allowedPrompts, toolInput: data)
    }

    var inputObject: [String: Any] {
        (try? JSONSerialization.jsonObject(with: toolInput)) as? [String: Any] ?? [:]
    }

    /// The first heading (or line) of the plan, for event feeds.
    var headline: String {
        guard let markdown else { return "leave plan mode (no plan text)" }
        let first = markdown.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let title = first.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
        return "plan: " + VisibleText.oneLine(title)
    }

    /// The plan in full, as written (Markdown), made visible.
    var text: String {
        var out = markdown.map(VisibleText.visible) ?? "(Claude Code sent no plan text.)"
        if let filePath { out += "\n\n(plan file: \(VisibleText.oneLine(filePath)))" }
        if let allowedPrompts {
            out += "\n\nallowedPrompts (deprecated; Claude Code says it ignores them):\n"
                + VisibleText.visible(allowedPrompts)
        }
        return out
    }
}
