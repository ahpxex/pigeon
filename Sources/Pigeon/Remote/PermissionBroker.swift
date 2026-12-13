import Foundation
import PigeonText

/// Tool approvals routed through Pigeon. A coding agent's PermissionRequest
/// hook (Claude Code, Codex) posts to the agent server's /permission and
/// blocks; the request waits here until someone decides — in the tab's
/// approval banner, remotely through the control CLI, or on a paired
/// iPhone — or until the hook goes away because the agent's own prompt was
/// answered first.
///
/// Requests are held only while something outside the terminal can answer
/// them (`isHolding`): Remote Control is on, or the iPhone link is on with
/// a phone paired. Otherwise the hook returns at once with no decision and
/// the agent asks in the terminal as if Pigeon weren't there.
///
/// Every request resolves exactly once (first decision wins). `release`
/// hands the decision back to the agent's own prompt: the hook prints
/// nothing, which both hosts treat as "no opinion".
///
/// Host behavior this relies on (verified 2026-11-16, Claude Code 2.1.325,
/// Codex 0.169): Claude Code shows its own dialog *while* the hook runs
/// and accepts whichever answer comes first, killing the hook when the
/// user answers locally. Codex shows "Running hook" and no dialog until
/// the hook returns, and kills it on Esc. A late hook decision applies in
/// both.
@MainActor
final class PermissionBroker: ObservableObject {
    static let shared = PermissionBroker()

    struct Request: Identifiable, Equatable {
        let id: String
        let surfaceID: String
        /// claude-code | codex
        let source: String
        let tool: String
        /// Everything the tool would run with, untruncated: the bare
        /// command/path when that is the only argument, else one
        /// `key: value` line per argument. This is what gets approved, so
        /// it is never shortened; control characters are made visible
        /// (\u{1B} etc.) so nothing can hide or rewrite what is shown.
        /// For a question or a plan: the whole form / plan as text.
        let input: String
        /// The model's own one-line description, when the host sent one.
        let description: String?
        let createdAt: Date
        /// What answering it means. Questions and plans are Claude Code
        /// tools whose permission prompt is the interaction itself; any
        /// other request (or one of those this version can't parse) is a
        /// plain tool approval.
        var kind: Kind = .tool

        enum Kind: Equatable {
            case tool
            case questions(QuestionForm)
            case plan(PlanReview)

            var name: String {
                switch self {
                case .tool: return "tool"
                case .questions: return "question"
                case .plan: return "plan"
                }
            }
        }

        /// A Claude Code question or plan this version couldn't parse: shown
        /// the generic way, but a bare allow would be ignored (Claude Code
        /// needs the answer in updatedInput), so it can only be answered in
        /// the terminal — or denied.
        var allowIsIgnored: Bool {
            kind == .tool && source == ActivityHooks.Source.claudeCode.rawValue
                && (tool == "AskUserQuestion" || tool == "ExitPlanMode")
        }

        /// Why `decision` can't answer this request, or nil when it can.
        /// A question needs answers (a bare allow is ignored by Claude
        /// Code), and only a question can be answered.
        func problem(with decision: Decision) -> String? {
            if decision == .allow, allowIsIgnored {
                return "Pigeon can't read this \(tool) request as a form, and Claude Code ignores "
                    + "a plain approval for it: answer it in the terminal, or deny it"
            }
            switch (decision, kind) {
            case (.allow, .questions):
                return "\(id) is a question, not an approval: answer it "
                    + "(`pigeon answer \(id) …`, see `pigeon approvals`)"
            case (.answer(let answers), .questions(let form)):
                return form.problem(with: answers)
            case (.answer, _):
                return "\(id) isn't a question; approve or deny it"
            default:
                return nil
            }
        }

        /// One line for notifications only — says so when it is cut.
        var summaryLine: String {
            switch kind {
            case .questions(let form): return "\(tool): \(form.headline)"
            case .plan(let plan): return "\(tool): \(plan.headline)"
            case .tool: break
            }
            let flat = input.replacingOccurrences(of: "\n", with: " ⏎ ")
            let head = flat.count > Self.summaryLimit
                ? String(flat.prefix(Self.summaryLimit))
                    + "… (\(input.count) characters in full: `pigeon approvals`)"
                : flat
            return head.isEmpty ? tool : "\(tool): \(head)"
        }

        static let summaryLimit = 160
    }

    enum Decision: Equatable {
        case allow
        case deny(reason: String?)
        /// Answers to a question, keyed by question text.
        case answer([String: String])
        /// No decision from Pigeon; the agent's own prompt decides.
        case release

        var label: String {
            switch self {
            case .allow: return "allowed"
            case .answer: return "answered"
            case .deny: return "denied"
            case .release: return "handed back to the agent's prompt"
            }
        }
    }

    enum Resolver {
        case pigeon
        /// The `pigeon` CLI.
        case remote
        /// A paired iPhone.
        case phone
        /// The hook went away: answered in the agent's own prompt, or the
        /// turn was interrupted.
        case agent
        case timeout
        /// The tab (and its agent) went away with the request pending.
        case tabClosed

        var label: String {
            switch self {
            case .pigeon: return "in Pigeon"
            case .remote: return "remotely"
            case .phone: return "from the iPhone"
            case .agent: return "in the terminal"
            case .timeout: return "after timing out"
            case .tabClosed: return "because the tab was closed"
            }
        }
    }

    /// The hook command's timeout is 3600 s and the reporter's request
    /// gives up at 3590 s; release before either so the host gets a clean
    /// "no decision" instead of a killed hook.
    static let holdLimit: TimeInterval = 3_480

    /// Whether new requests are held for a decision (see the type's notes).
    static var isHolding: Bool {
        RemoteControl.shared.isEnabled || MobileService.shared.takesApprovals
    }

    @Published private(set) var pending: [Request] = []
    private var continuations: [String: CheckedContinuation<Decision, Never>] = [:]

    private init() {}

    func requests(for surfaceID: String) -> [Request] {
        pending.filter { $0.surfaceID == surfaceID }
    }

    func request(id: String) -> Request? {
        pending.first { $0.id == id }
    }

    /// Wait for a decision on `request`.
    func hold(_ request: Request) async -> Decision {
        await withCheckedContinuation { continuation in
            continuations[request.id] = continuation
            pending.append(request)
            AgentSessions.shared.approvalRequested(request)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.holdLimit * 1_000_000_000))
                self?.resolve(id: request.id, decision: .release, by: .timeout)
            }
        }
    }

    /// Returns false when the request no longer exists (already decided)
    /// or `decision` can't answer it (see `Request.problem(with:)`;
    /// callers that report to someone check that first).
    @discardableResult
    func resolve(id: String, decision: Decision, by resolver: Resolver) -> Bool {
        let request = pending.first { $0.id == id }
        if let request, let problem = request.problem(with: decision) {
            Ghostty.logger.error("refused a decision for approval \(id, privacy: .public): \(problem, privacy: .public)")
            return false
        }
        guard let continuation = continuations.removeValue(forKey: id) else { return false }
        pending.removeAll { $0.id == id }
        if let request {
            AgentSessions.shared.approvalResolved(request, decision: decision, by: resolver)
        }
        continuation.resume(returning: decision)
        return true
    }

    /// Hand every pending request back to its agent's own prompt once
    /// nothing outside the terminal can answer it anymore (Remote Control
    /// and the iPhone link were both turned off, or the last phone was
    /// unpaired).
    func releaseUnlessHolding() {
        guard !Self.isHolding else { return }
        for request in pending {
            resolve(id: request.id, decision: .release, by: .pigeon)
        }
    }

    /// Release every request of a surface (its tab closed).
    func releaseAll(surfaceID: String) {
        for request in requests(for: surfaceID) {
            resolve(id: request.id, decision: .release, by: .tabClosed)
        }
    }

    // MARK: Building requests from hook input

    static func makeRequest(json: [String: Any], surfaceID: String) -> Request {
        // Every string that reaches the approver is made visible; the
        // one-line fields also lose their newlines so they can't fake
        // extra lines of input.
        let rawTool = (json["tool_name"] as? String) ?? "tool"
        let tool = oneLine(rawTool)
        let source = (json["pigeon_source"] as? String) ?? (json["source"] as? String) ?? "agent"
        if source == ActivityHooks.Source.claudeCode.rawValue,
           let input = json["tool_input"] as? [String: Any] {
            let kind: Request.Kind?
            switch rawTool {
            case "AskUserQuestion": kind = QuestionForm.parse(input).map(Request.Kind.questions)
            case "ExitPlanMode": kind = PlanReview.parse(input).map(Request.Kind.plan)
            default: kind = nil
            }
            if let kind {
                let text: String
                switch kind {
                case .questions(let form): text = form.text
                case .plan(let plan): text = plan.text
                case .tool: text = ""
                }
                return Request(
                    id: newID(), surfaceID: surfaceID, source: oneLine(source), tool: tool,
                    input: text, description: nil, createdAt: Date(), kind: kind)
            }
        }
        guard let input = json["tool_input"] as? [String: Any] else {
            // Not an object (a bare string or array from some host or
            // version): shown whole. Dropping it would put an empty input
            // in front of the approver while Allow approves the real one.
            let raw = json["tool_input"]
            let shown = raw == nil || raw is NSNull ? "" : visible(text(of: raw!))
            return Request(
                id: newID(), surfaceID: surfaceID, source: oneLine(source), tool: tool,
                input: shown, description: nil, createdAt: Date())
        }
        // The description is only lifted out of the arguments when it is a
        // non-empty string shown separately; anything else stays in the
        // rendered arguments, so nothing approved is ever hidden.
        let description = (input["description"] as? String)
            .map(oneLine)
            .flatMap { $0.isEmpty ? nil : $0 }
        var arguments = input
        let rawDescription = input["description"]
        // null / "" carry nothing that could be hidden; Codex sends null.
        if description != nil || rawDescription is NSNull
            || (rawDescription as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "" {
            arguments.removeValue(forKey: "description")
        }
        return Request(
            id: newID(),
            surfaceID: surfaceID,
            source: oneLine(source),
            tool: tool,
            input: render(arguments),
            description: description,
            createdAt: Date())
    }

    /// The bare value when there is a single string argument, else one
    /// `key: value` line per argument. A single argv-style array keeps its
    /// element boundaries (`["rm", "a b"]` is not `rm a b`).
    private static func render(_ arguments: [String: Any]) -> String {
        if arguments.count == 1, let only = arguments.first {
            if let string = only.value as? String { return visible(string) }
            if let parts = only.value as? [String],
               let data = try? JSONSerialization.data(withJSONObject: parts, options: [.withoutEscapingSlashes]),
               let json = String(data: data, encoding: .utf8) {
                return visible(json)
            }
        }
        return arguments.keys.sorted().map { key in
            "\(oneLine(key)): \(visible(text(of: arguments[key]!)))"
        }.joined(separator: "\n")
    }

    private static func text(of value: Any) -> String {
        if let string = value as? String { return string }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(
               withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return String(describing: value)
    }

    private static func oneLine(_ text: String) -> String { VisibleText.oneLine(text) }

    private static func visible(_ text: String) -> String { VisibleText.visible(text) }

    /// Short, typeable id ("p" + 5 hex digits), unique among pending.
    private static func newID() -> String {
        while true {
            let id = "p" + String(format: "%05x", Int.random(in: 0..<0x100000))
            if !PermissionBroker.shared.continuations.keys.contains(id) { return id }
        }
    }
}
