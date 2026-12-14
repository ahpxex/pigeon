import Foundation
import PigeonLink

/// pi's session file (`~/.pi/agent/sessions/--<cwd>--/<time>_<session>.jsonl`).
///
/// The first line is the session header; every entry after it has an `id`
/// and a `parentId`, and the conversation is the path from the latest
/// entry back through its parents. pi's own rule (`_buildIndex`): the leaf
/// is the last entry written, whatever its type. Going back to an earlier
/// point (`/tree`) moves the leaf in memory only — the next entry written
/// hangs off the new point, so the file's last entry is the leaf again
/// (until then, the timeline shows the branch left behind). A compaction
/// is an entry in the chain like any other: what came before stays on the
/// path. `/fork` and `/clone` write the whole path into the new session's
/// file, so a file never goes on from another one.
///
/// Unlike Claude Code, an assistant message is one entry (its text,
/// thinking and tool calls are its blocks), and each tool result is an
/// entry of its own in the chain, matched to its call by `toolCallId`.
///
/// What's shown (measured on pi 1.9.0): prompts, the agent's text and
/// thinking, tool calls with their results, shell commands the user ran
/// from pi's prompt (`!cmd`), extension messages pi displays, and notices
/// for compaction, coming back from another branch, interruptions and
/// errors. System messages, model and thinking-level changes, labels and
/// extension state aren't the conversation and are left out (they're still
/// links in the chain).
public final class PiTranscript: TranscriptReader {
    enum Piece: Equatable {
        case prompt(String)
        case text(String)
        case thinking
        case tool(id: String, call: ToolCall)
        case notice(String)
    }

    struct Node {
        var parent: String?
        var pieces: [Piece]
    }

    private(set) var nodes: [String: Node] = [:]
    private(set) var leaf: String?
    private var calls: [String: (name: String, arguments: [String: Any])] = [:]
    private var results: [String: ToolResult] = [:]

    public init() {}

    public func ingest(_ line: Data) {
        guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let id = entry["id"] as? String, let type = entry["type"] as? String, type != "session"
        else { return }
        var pieces: [Piece] = []
        switch type {
        case "message":
            pieces = message(entry["message"] as? [String: Any] ?? [:], entry: id)
        case "compaction":
            pieces = [.notice("Conversation compacted")]
        case "branch_summary":
            pieces = [.notice("Came back from another branch")]
        case "custom_message":
            pieces = custom(entry)
        default:
            break
        }
        nodes[id] = Node(parent: entry["parentId"] as? String, pieces: pieces)
        leaf = id
    }

    public func window(limit: Int, budget: Int) -> TranscriptWindow {
        var newestFirst: [Link.Agent.Item] = []
        var size = 0
        var visited = Set<String>()
        var cursor = leaf
        while let id = cursor, let node = nodes[id], visited.insert(id).inserted {
            for (index, piece) in node.pieces.enumerated().reversed() {
                if newestFirst.count >= limit || (size >= budget && !newestFirst.isEmpty) {
                    return TranscriptWindow(items: newestFirst.reversed(), hasOlder: true)
                }
                let item = self.item(piece, id: index == 0 ? id : "\(id)#\(index)")
                newestFirst.append(item)
                size += ClaudeTranscript.size(of: item)
            }
            cursor = node.parent
        }
        // Stopped at a parent that isn't loaded: the file was read from
        // part-way through, and there is more before it.
        let hasOlder = cursor.map { nodes[$0] == nil && !visited.contains($0) } ?? false
        return TranscriptWindow(items: newestFirst.reversed(), hasOlder: hasOlder, cutShort: hasOlder)
    }

    // MARK: Entries

    private func message(_ message: [String: Any], entry: String) -> [Piece] {
        switch message["role"] as? String {
        case "user":
            let text = ToolResult.text(of: message["content"])
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [.prompt(TranscriptText.cut(TranscriptText.prose(text), limit: ClaudeTranscript.promptLimit))]
        case "assistant":
            return assistant(message)
        case "toolResult":
            if let id = message["toolCallId"] as? String {
                let call = calls[id]
                results[id] = PiTools.result(name: call?.name ?? message["toolName"] as? String,
                                             arguments: call?.arguments ?? [:], message: message)
            }
            return []
        case "bashExecution":
            // A command the user ran from pi's prompt, with its output.
            let command = message["command"] as? String ?? ""
            let call = ToolCall.make(name: "bash", summary: command.isEmpty ? nil : command,
                                     purpose: "Run by you", input: ["command": command])
            let cancelled = message["cancelled"] as? Bool == true
            let exit = message["exitCode"] as? Int
            var output = message["output"] as? String ?? ""
            if cancelled { output += output.isEmpty ? "Cancelled" : "\n[Cancelled]" }
            results[entry] = ToolResult(failed: cancelled || (exit.map { $0 != 0 } ?? false),
                                        output: ToolResult.output(output))
            return [.tool(id: entry, call: call)]
        case "custom":
            return custom(message)
        default:
            // system, and roles pi or its extensions add later.
            return []
        }
    }

    private func assistant(_ message: [String: Any]) -> [Piece] {
        var pieces: [Piece] = (message["content"] as? [[String: Any]] ?? []).compactMap { block in
            switch block["type"] as? String {
            case "text":
                let text = block["text"] as? String ?? ""
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return .text(TranscriptText.cut(TranscriptText.prose(text), limit: ClaudeTranscript.textLimit))
            case "thinking":
                return .thinking
            case "toolCall":
                guard let id = block["id"] as? String, let name = block["name"] as? String else { return nil }
                let arguments = block["arguments"] as? [String: Any] ?? [:]
                calls[id] = (name, arguments)
                return .tool(id: id, call: PiTools.call(name: name, arguments: arguments))
            default:
                return nil
            }
        }
        switch message["stopReason"] as? String {
        case "aborted":
            pieces.append(.notice("Interrupted"))
        case "error":
            let error = (message["errorMessage"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            pieces.append(notice(error.isEmpty ? "The request failed" : "The request failed: \(error)"))
        case "length":
            pieces.append(.notice("The reply was cut off at the output limit"))
        default:
            break
        }
        return pieces
    }

    /// An extension's message: shown when pi shows it (`display`).
    private func custom(_ message: [String: Any]) -> [Piece] {
        guard message["display"] as? Bool == true else { return [] }
        let text = ToolResult.text(of: message["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? [] : [notice(text)]
    }

    private func notice(_ text: String) -> Piece {
        .notice(TranscriptText.cut(TranscriptText.prose(text), limit: ClaudeTranscript.noticeLimit))
    }

    // MARK: Items

    private func item(_ piece: Piece, id: String) -> Link.Agent.Item {
        switch piece {
        case .prompt(let text): return Link.Agent.Item(id: id, content: .prompt(text))
        case .text(let text): return Link.Agent.Item(id: id, content: .text(text))
        case .thinking: return Link.Agent.Item(id: id, content: .thinking)
        case .notice(let text): return Link.Agent.Item(id: id, content: .notice(text))
        case .tool(let toolID, let call):
            let result = results[toolID]
            let status: Link.Agent.Tool.Status = result.map { $0.failed ? .failed : .done } ?? .running
            return Link.Agent.Item(id: id, content: .tool(Link.Agent.Tool(
                name: call.name, summary: call.summary, purpose: call.purpose, detail: call.detail,
                status: status, output: result?.output, diff: result?.diff)))
        }
    }
}

/// pi's tools as the phone shows them (the built-in ones and the MCP and
/// subagent tools of common extensions, measured on pi 1.9.0). Tools this
/// doesn't know show their input as JSON.
enum PiTools {
    static func call(name: String, arguments input: [String: Any]) -> ToolCall {
        let string = { (key: String) in (input[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func call(_ summary: String?, purpose: String? = nil, detail: String? = nil) -> ToolCall {
            ToolCall.make(name: name, summary: summary, purpose: purpose, detail: detail, input: input)
        }
        switch name {
        case "bash":
            return call(string("command"))
        case "read":
            var path = string("path")
            let offset = input["offset"] as? Int, limit = input["limit"] as? Int
            if offset != nil || limit != nil {
                let range = [offset.map { "from line \($0)" }, limit.map { "\($0) lines" }].compactMap { $0 }
                path = path.map { "\($0) (\(range.joined(separator: ", ")))" }
            }
            return call(path)
        case "edit", "write", "ls":
            return call(string("path"))
        case "grep":
            let scope = [string("path"), string("glob")].compactMap { $0 }.joined(separator: " ")
            return call(string("pattern").map { scope.isEmpty ? $0 : "\($0) in \(scope)" })
        case "find":
            return call(string("pattern").map { pattern in string("path").map { "\(pattern) in \($0)" } ?? pattern })
        case "mcpScript":
            return call("Script", detail: string("code"))
        case "subagent":
            let tasks = (input["tasks"] as? [[String: Any]] ?? []).map { task in
                [task["agent"] as? String, task["task"] as? String].compactMap { $0 }.joined(separator: ": ")
            }
            if let task = string("task") {
                return call(task, purpose: string("agent"))
            }
            return call(tasks.isEmpty ? nil : "\(tasks.count) task\(tasks.count == 1 ? "" : "s")",
                        purpose: string("agent"), detail: tasks.isEmpty ? nil : tasks.joined(separator: "\n"))
        case _ where name == "mcp" || name.hasPrefix("mcp__"):
            // A call through the MCP adapter names the server's tool; its
            // other forms (search, describe, connect) show as JSON.
            guard let tool = string("tool") else { return call(nil) }
            let arguments = (input["args"] as? [String: Any]).flatMap(ToolCall.prettyJSON)
                ?? (input["args"] as? String)
            return call(tool, detail: arguments)
        default:
            return call(nil)
        }
    }

    /// `message` is the toolResult message; an edit's `details.patch` is
    /// a unified diff. A write's result says nothing about the file, so
    /// what was written comes from the call (as added lines, whether or
    /// not the file was there before).
    static func result(name: String?, arguments: [String: Any], message: [String: Any]) -> ToolResult {
        let failed = message["isError"] as? Bool ?? false
        if !failed {
            let details = message["details"] as? [String: Any]
            if name == "edit", let patch = details?["patch"] as? String {
                let hunks = TranscriptDiff.unified(patch)
                if !hunks.isEmpty { return ToolResult(failed: false, output: nil, diff: TranscriptDiff.capped(hunks)) }
            }
            if name == "write", let content = arguments["content"] as? String {
                return ToolResult(failed: false, output: nil, diff: TranscriptDiff.capped(TranscriptDiff.added(content)))
            }
        }
        return ToolResult(failed: failed, output: ToolResult.output(ToolResult.text(of: message["content"]),
                                                                    read: name == "read"))
    }
}
