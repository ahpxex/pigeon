import Foundation
import PigeonLink
import PigeonText

/// Codex's rollout (`~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<session>.jsonl`).
///
/// A rollout logs two layers: the model's raw input and output
/// (`response_item`: most tool calls go through one code-running tool),
/// and the items Codex itself shows (`event_msg` / `item_completed`: the
/// user's message, the agent's messages, reasoning, commands with their
/// output, file changes with diffs, MCP calls, web searches). The phone
/// gets the second layer, in file order — measured on Codex 0.177, where
/// items are only written once complete (so a running command shows up
/// when it finishes). One rollout is linear: no parent links. A rewind
/// goes on in a new rollout that keeps part of the one before
/// (CodexHistory); TranscriptFile reads that part first, so the reader
/// still sees one conversation in order. Interrupted turns
/// (`turn_aborted`) and compactions are notices.
public final class CodexTranscript: TranscriptReader {
    private var items: [Link.Agent.Item] = []
    private var index: [String: Int] = [:]
    private var midFile = false

    static let promptLimit = 16_000
    static let textLimit = 32_000

    public init() {}

    public func startsMidFile() { midFile = true }

    public func ingest(_ line: Data) {
        guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              entry["type"] as? String == "event_msg",
              let payload = entry["payload"] as? [String: Any]
        else { return }
        switch payload["type"] as? String {
        case "item_completed":
            guard let item = payload["item"] as? [String: Any], let id = item["id"] as? String else { return }
            for (offset, content) in Self.contents(of: item).enumerated() {
                put(Link.Agent.Item(id: offset == 0 ? id : "\(id)#\(offset)", content: content))
            }
        case "turn_aborted":
            let turn = payload["turn_id"] as? String ?? "turn-\(items.count)"
            let notice = switch payload["reason"] as? String {
            case nil, "interrupted": "Interrupted"
            case let reason?: "Turn ended: \(TranscriptText.line(reason, limit: 100))"
            }
            put(Link.Agent.Item(id: "\(turn)#aborted", content: .notice(notice)))
        default:
            return
        }
    }

    public func window(limit: Int, budget: Int) -> TranscriptWindow {
        var newestFirst: [Link.Agent.Item] = []
        var size = 0
        for item in items.reversed() {
            if newestFirst.count >= limit || (size >= budget && !newestFirst.isEmpty) {
                return TranscriptWindow(items: newestFirst.reversed(), hasOlder: true)
            }
            newestFirst.append(item)
            size += ClaudeTranscript.size(of: item)
        }
        return TranscriptWindow(items: newestFirst.reversed(), hasOlder: midFile, cutShort: midFile)
    }

    private func put(_ item: Link.Agent.Item) {
        if let at = index[item.id] {
            items[at] = item
        } else {
            index[item.id] = items.count
            items.append(item)
        }
    }

    // MARK: Items

    static func contents(of item: [String: Any]) -> [Link.Agent.Content] {
        let string = { (key: String) in (item[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch item["type"] as? String {
        case "UserMessage":
            let parts = (item["content"] as? [[String: Any]] ?? []).compactMap { part -> String? in
                switch part["type"] as? String {
                case "text": return part["text"] as? String
                case "local_image", "image": return "[Image]"
                default: return nil
                }
            }
            var text = parts.joined(separator: "\n")
            // The user's answer to a question the agent asked.
            if let inner = tag("send_user_message_question_reply", in: text) { text = inner }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [.prompt(TranscriptText.cut(TranscriptText.prose(text), limit: promptLimit))]

        case "AgentMessage":
            var text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                .joined(separator: "\n")
            // Questions the agent asks with the message, as a list.
            for question in item["questions"] as? [[String: Any]] ?? [] {
                guard let title = question["title"] as? String else { continue }
                text += "\n\n**\(title)**"
                for option in question["options"] as? [String] ?? [] { text += "\n- \(option)" }
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [.text(TranscriptText.cut(TranscriptText.prose(text), limit: textLimit))]

        case "Reasoning":
            return [.thinking]

        case "CommandExecution":
            let argv = item["command"] as? [String] ?? []
            let status: Link.Agent.Tool.Status =
                item["status"] as? String == "failed" || (item["exit_code"] as? Int).map({ $0 != 0 }) == true
                ? .failed : .done
            return [tool("Shell", summary: script(argv), status: status, output: item["aggregated_output"] as? String)]

        case "FileChange":
            let changes = item["changes"] as? [String: Any] ?? [:]
            let failed = item["status"] as? String == "failed"
            return changes.keys.sorted().compactMap { path -> Link.Agent.Content? in
                guard let change = changes[path] as? [String: Any] else { return nil }
                let kind = change["type"] as? String
                var hunks: [TranscriptDiff.Raw] = []
                if let diff = change["unified_diff"] as? String {
                    hunks = TranscriptDiff.unified(diff)
                } else if kind == "add", let content = change["content"] as? String {
                    hunks = TranscriptDiff.added(content)
                }
                let moved = (change["move_path"] as? String).map { " → \($0)" } ?? ""
                let name = kind == "add" ? "Add" : kind == "delete" ? "Delete" : "Edit"
                var content = tool(name, summary: path + moved, status: failed ? .failed : .done,
                                   output: failed ? (item["stderr"] as? String) : nil)
                if case .tool(var shown) = content, !hunks.isEmpty {
                    shown.diff = TranscriptDiff.capped(hunks)
                    content = .tool(shown)
                }
                return content
            }

        case "McpToolCall":
            let name = [string("server"), string("tool")].compactMap { $0 }.joined(separator: ".")
            let result = item["result"] as? [String: Any]
            let failed = item["status"] as? String == "failed" || result?["isError"] as? Bool == true
            let text = (result?["content"] as? [[String: Any]] ?? []).compactMap { block -> String? in
                switch block["type"] as? String {
                case "text": block["text"] as? String
                case "image": "[Image]"
                default: nil
                }
            }.joined(separator: "\n")
            let call = ClaudeTools.call(name: name.isEmpty ? "MCP" : name, input: item["arguments"] as? [String: Any] ?? [:])
            return [.tool(Link.Agent.Tool(
                name: call.name, summary: call.summary, detail: call.detail, status: failed ? .failed : .done,
                output: clippedOutput(text)))]

        case "Extension":
            switch string("kind") {
            case "web.search":
                let action = (item["action"] as? [String: Any])?["type"] as? String
                return [tool("Web search", summary: string("query") ?? action ?? "", status: .done, output: nil)]
            case "image_gen.generation":
                let failed = item["status"] as? String == "failed" || (item["failure"].map { !($0 is NSNull) } ?? false)
                return [tool("Image", summary: string("revisedPrompt") ?? "", status: failed ? .failed : .done,
                             output: string("savedPath"))]
            case "clock.sleep":
                let seconds = (item["durationMs"] as? Double).map { $0 / 1000 }
                return [tool("Sleep", summary: seconds.map { "\($0.formatted(.number.precision(.fractionLength(0...1)))) s" } ?? "",
                             status: .done, output: nil)]
            default:
                return [tool(string("kind") ?? "Extension", summary: "", status: .done, output: nil)]
            }

        case "ImageView":
            return [tool("View image", summary: string("path") ?? "", status: .done, output: nil)]

        case "ContextCompaction":
            return [.notice("Conversation compacted")]

        default:
            return []
        }
    }

    private static func tool(_ name: String, summary: String, status: Link.Agent.Tool.Status,
                             output: String?) -> Link.Agent.Content {
        let line = TranscriptText.line(summary)
        // The input says what runs: shown whole when the line had to be
        // cut or flattened, nothing in it stripped (output() is for results).
        let detail = summary.count > 120 || summary.contains("\n")
            ? TranscriptText.clip(VisibleText.visible(summary), head: ClaudeTools.detailHead, tail: 0) : nil
        return .tool(Link.Agent.Tool(name: name, summary: line, detail: detail, status: status,
                                     output: output.flatMap(clippedOutput)))
    }

    private static func clippedOutput(_ text: String) -> Link.Agent.Clipped? {
        let output = TranscriptText.output(text)
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return TranscriptText.clip(output, head: ClaudeTools.outputHead, tail: ClaudeTools.outputTail)
    }

    /// What a command ran: the script given to `zsh -lc` (how Codex runs
    /// commands), or the argv as one line.
    static func script(_ argv: [String]) -> String {
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish"]
        if argv.count >= 3, shells.contains((argv[0] as NSString).lastPathComponent),
           ["-lc", "-c", "-ic"].contains(argv[1]) {
            return argv[2]
        }
        return argv.joined(separator: " ")
    }

    private static func tag(_ name: String, in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<\(name)>"), trimmed.hasSuffix("</\(name)>") else { return nil }
        return String(trimmed.dropFirst(name.count + 2).dropLast(name.count + 3))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
