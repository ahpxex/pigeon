import Foundation
import PigeonLink
import PigeonText

/// A tool call as the phone shows it, worked out once when the call is
/// read: a one-line summary per tool (the command, the file, the
/// pattern), what the agent said it's for, and the full input when the
/// summary isn't all of it.
struct ToolCall: Equatable {
    var name: String
    var summary: String
    var purpose: String?
    var detail: Link.Agent.Clipped?
}

/// What came back: the output the agent saw (clipped), or what an edit
/// changed.
struct ToolResult: Equatable {
    var failed: Bool
    var output: Link.Agent.Clipped?
    var diff: [Link.Agent.Hunk]?
}

/// Claude Code's tools, read from `tool_use` inputs and their results.
/// Tools this doesn't know (MCP tools, new ones) show their input as JSON.
enum ClaudeTools {
    static let detailHead = 4000
    static let outputHead = 2500
    static let outputTail = 1000
    static let diffLines = 200

    static func call(name: String, input: [String: Any]) -> ToolCall {
        let string = { (key: String) in (input[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func call(_ summary: String?, purpose: String? = nil, detail: String? = nil) -> ToolCall {
            // When the line had to be cut or flattened, the whole input is
            // there to expand.
            let line = summary.map { TranscriptText.line($0) } ?? compactJSON(input)
            let full = detail ?? summary.flatMap { $0.count > 120 || $0.contains("\n") ? $0 : nil }
            return ToolCall(name: TranscriptText.line(name, limit: 120), summary: line,
                            purpose: purpose.map { TranscriptText.line($0, limit: 300) },
                            // The input says what runs: nothing in it is
                            // stripped or hidden (output() is for results).
                            detail: full.map { TranscriptText.clip(VisibleText.visible($0), head: detailHead, tail: 0) })
        }
        switch name {
        case "Bash":
            return call(string("command"), purpose: string("description"))
        case "Read":
            var path = string("file_path")
            if let offset = input["offset"] as? Int {
                let limit = input["limit"] as? Int
                path = path.map { "\($0) (from line \(offset)\(limit.map { ", \($0) lines" } ?? ""))" }
            }
            return call(path)
        case "Write", "Edit", "MultiEdit":
            return call(string("file_path"))
        case "NotebookEdit":
            return call(string("notebook_path"))
        case "Glob":
            return call(string("pattern").map { pattern in string("path").map { "\(pattern) in \($0)" } ?? pattern })
        case "Grep":
            let scope = [string("path"), string("glob")].compactMap { $0 }.joined(separator: " ")
            return call(string("pattern").map { scope.isEmpty ? $0 : "\($0) in \(scope)" })
        case "WebFetch":
            return call(string("url"), purpose: string("prompt"))
        case "WebSearch":
            return call(string("query"))
        case "Agent", "Task":
            return call(string("description"), purpose: string("subagent_type"), detail: string("prompt"))
        case "TodoWrite":
            let todos = input["todos"] as? [[String: Any]] ?? []
            let list = todos.map { todo -> String in
                let mark = switch todo["status"] as? String {
                case "completed": "☑"
                case "in_progress": "◐"
                default: "☐"
                }
                return "\(mark) \(todo["content"] as? String ?? "")"
            }.joined(separator: "\n")
            return call("\(todos.count) to-do\(todos.count == 1 ? "" : "s")", detail: list)
        case "AskUserQuestion":
            let questions = (input["questions"] as? [[String: Any]] ?? []).compactMap { $0["question"] as? String }
            return call(questions.first, detail: questions.count > 1 ? questions.joined(separator: "\n") : nil)
        case "ExitPlanMode":
            return call("Plan", detail: string("plan"))
        default:
            let summary = compactJSON(input)
            return call(nil, detail: summary.count > 100 ? prettyJSON(input) : nil)
        }
    }

    /// `block` is the `tool_result` content block; `entry` the row's
    /// `toolUseResult`, which says more than the text the model saw (an
    /// edit's patch, a subagent left running in the background).
    static func result(name: String?, block: [String: Any], entry: Any?) -> ToolResult {
        let failed = block["is_error"] as? Bool ?? false
        let details = entry as? [String: Any]
        let text = resultText(block["content"])
        if !failed {
            if let diff = diff(details) { return ToolResult(failed: false, output: nil, diff: diff) }
            if name == "Agent" || name == "Task", details?["isAsync"] as? Bool == true {
                // The launch result is internal metadata, not for the user.
                return ToolResult(failed: false, output: Link.Agent.Clipped(head: "Running in the background"))
            }
        }
        let output = TranscriptText.output(text)
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ToolResult(failed: failed, output: nil)
        }
        let (head, tail) = name == "Read" ? (1200, 400) : (outputHead, outputTail)
        return ToolResult(failed: failed, output: TranscriptText.clip(output, head: head, tail: tail))
    }

    private static func resultText(_ content: Any?) -> String {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]] else { return "" }
        return blocks.compactMap { block -> String? in
            switch block["type"] as? String {
            case "text": block["text"] as? String
            case "image": "[Image]"
            default: nil
            }
        }.joined(separator: "\n")
    }

    /// An edit's hunks (Edit, MultiEdit, Write over a file), or a new
    /// file's lines as one added hunk — at most `diffLines` lines, the rest
    /// counted. Never the file's original content.
    private static func diff(_ details: [String: Any]?) -> [Link.Agent.Hunk]? {
        guard let details else { return nil }
        var hunks: [(old: Int, new: Int, lines: [String])] = []
        if let patch = details["structuredPatch"] as? [[String: Any]], !patch.isEmpty {
            hunks = patch.map { hunk in
                (hunk["oldStart"] as? Int ?? 0, hunk["newStart"] as? Int ?? 0, hunk["lines"] as? [String] ?? [])
            }
        } else if details["type"] as? String == "create", let content = details["content"] as? String {
            var lines = content.components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            hunks = [(0, 1, lines.map { "+" + $0 })]
        } else {
            return nil
        }
        var budget = diffLines
        var out: [Link.Agent.Hunk] = []
        for hunk in hunks {
            guard budget > 0 else {
                out[out.count - 1].omitted += hunk.lines.count
                continue
            }
            // Not `line`: a diff line's leading space and indentation matter.
            let kept = hunk.lines.prefix(budget).map { TranscriptText.cut(VisibleText.visible($0), limit: 400) }
            budget -= kept.count
            out.append(Link.Agent.Hunk(oldStart: hunk.old, newStart: hunk.new, lines: kept,
                                       omitted: hunk.lines.count - kept.count))
        }
        return out
    }

    private static func compactJSON(_ input: [String: Any]) -> String {
        guard !input.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "" }
        return TranscriptText.line(String(decoding: data, as: UTF8.self), limit: 200)
    }

    private static func prettyJSON(_ input: [String: Any]) -> String? {
        guard !input.isEmpty,
              let data = try? JSONSerialization.data(
                withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
