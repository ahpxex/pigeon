import Foundation
import PigeonLink

/// The latest part of a session's timeline, oldest first.
public struct TranscriptWindow: Equatable, Sendable {
    public var items: [Link.Agent.Item]
    /// The transcript holds older items than these.
    public var hasOlder: Bool
    /// The window has room for more, but the path back stopped at an entry
    /// that wasn't read (the file was read from part-way through).
    public var cutShort: Bool

    public init(items: [Link.Agent.Item], hasOlder: Bool, cutShort: Bool = false) {
        self.items = items; self.hasOlder = hasOlder; self.cutShort = cutShort
    }

    public static let empty = TranscriptWindow(items: [], hasOlder: false)
}

/// Reads one agent's transcript format, a line at a time, and answers with
/// the session's timeline as it stands.
public protocol TranscriptReader: AnyObject {
    /// One complete line of the transcript (no newline). Lines that aren't
    /// what the reader expects are skipped.
    func ingest(_ line: Data)
    /// See the extension; called before any line when reading starts mid-file.
    func startsMidFile()
    /// The newest items, at most `limit` of them and about `budget` bytes.
    func window(limit: Int, budget: Int) -> TranscriptWindow
}

extension TranscriptReader {
    /// The file is being read from part-way through: whatever came before
    /// the first line handed over wasn't read. Readers whose format says
    /// where the conversation starts (Claude Code's parent links) don't
    /// need this.
    public func startsMidFile() {}
}

/// Claude Code's transcript (`~/.claude/projects/<dir>/<session>.jsonl`).
///
/// Every entry that is part of the conversation has a `uuid` and a
/// `parentUuid`, and the conversation is the path from the latest entry
/// back through its parents — not the file's order: rewinding keeps the
/// abandoned branch in the file, and the new prompt's parent is the point
/// rewound to. Compaction starts a new root whose `logicalParentUuid` is
/// the old leaf, so the path continues into what came before.
///
/// One assistant message is written as several entries (one content block
/// each, chained), and a turn's parallel tool calls are blocks of one
/// message. Each result's parent is its own call, and what follows the
/// results hangs off whichever result was written last — measured with
/// three parallel Bash calls, the slowest first: the next entry's parent
/// was the first call's result, so the path from it skips the other two
/// calls. So when the path reaches an assistant entry, every entry of that
/// message comes along, in file order, and the path goes on from the
/// first one's parent. Results are matched to calls by `tool_use_id`, and
/// an entry that is only a result isn't taken as the leaf.
///
/// What's shown (measured on Claude Code 2.1.346): typed prompts and ones
/// queued while the agent worked (a `queued_command` attachment, not a user
/// row), the agent's text and thinking (one content block per entry),
/// tool calls with their results, and notices for compaction, finished
/// background tasks, subagents reporting back and interruptions. Hook
/// output, system reminders, slash-command echoes and the compaction
/// summary are the agent's context, not the conversation, and are left out.
public final class ClaudeTranscript: TranscriptReader {
    enum Piece: Equatable {
        case prompt(String)
        case text(String)
        case thinking
        case tool(id: String, call: ToolCall)
        case notice(String)
    }

    struct Node {
        var parent: String?
        /// An assistant entry's `message.id`.
        var message: String?
        var pieces: [Piece]
    }

    static let promptLimit = 16_000
    static let textLimit = 32_000
    static let noticeLimit = 2_000

    private(set) var nodes: [String: Node] = [:]
    private var toolNames: [String: String] = [:]
    private var results: [String: ToolResult] = [:]
    private(set) var leaf: String?
    /// Each assistant message's entries, in file order.
    private var messages: [String: [String]] = [:]

    public init() {}

    public func ingest(_ line: Data) {
        guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let uuid = entry["uuid"] as? String, entry.keys.contains("parentUuid"),
              entry["isSidechain"] as? Bool != true
        else { return }
        let parent = entry["parentUuid"] as? String ?? entry["logicalParentUuid"] as? String
        var pieces: [Piece] = []
        var onlyResults = false
        switch entry["type"] as? String {
        case "user": (pieces, onlyResults) = user(entry)
        case "assistant": pieces = assistant(entry)
        case "system":
            if entry["subtype"] as? String == "compact_boundary" { pieces = [.notice("Conversation compacted")] }
        case "attachment":
            if let prompt = queuedPrompt(entry["attachment"] as? [String: Any]) { pieces = [.prompt(prompt)] }
        default: break
        }
        var message: String?
        if entry["type"] as? String == "assistant",
           let id = (entry["message"] as? [String: Any])?["id"] as? String {
            message = id
            if nodes[uuid] == nil { messages[id, default: []].append(uuid) }
        }
        nodes[uuid] = Node(parent: parent, message: message, pieces: pieces)
        if !onlyResults { leaf = uuid }
    }

    public func window(limit: Int, budget: Int) -> TranscriptWindow {
        var newestFirst: [Link.Agent.Item] = []
        var size = 0
        var visited = Set<String>()
        var cursor = leaf
        while let id = cursor, let node = nodes[id], !visited.contains(id) {
            // The whole message this entry is part of (see above).
            let group = node.message.flatMap { messages[$0] }.flatMap { $0.contains(id) ? $0 : nil } ?? [id]
            for member in group.reversed() where visited.insert(member).inserted {
                guard let entry = nodes[member] else { continue }
                for (index, piece) in entry.pieces.enumerated().reversed() {
                    if newestFirst.count >= limit || (size >= budget && !newestFirst.isEmpty) {
                        return TranscriptWindow(items: newestFirst.reversed(), hasOlder: true)
                    }
                    let item = self.item(piece, id: index == 0 ? member : "\(member)#\(index)")
                    newestFirst.append(item)
                    size += Self.size(of: item)
                }
            }
            cursor = nodes[group[0]]?.parent
        }
        // Stopped at a parent that isn't loaded: the file was read from
        // part-way through, and there is more before it.
        let hasOlder = cursor.map { nodes[$0] == nil && !visited.contains($0) } ?? false
        return TranscriptWindow(items: newestFirst.reversed(), hasOlder: hasOlder, cutShort: hasOlder)
    }

    // MARK: Entries

    private func user(_ entry: [String: Any]) -> ([Piece], onlyResults: Bool) {
        let message = entry["message"] as? [String: Any]
        let origin = (entry["origin"] as? [String: Any])?["kind"] as? String
        if let text = message?["content"] as? String {
            return (userText(text, entry: entry, origin: origin).map { [$0] } ?? [], false)
        }
        guard let blocks = message?["content"] as? [[String: Any]] else { return ([], false) }
        var texts: [String] = []
        var sawResult = false
        let results = blocks.filter { $0["type"] as? String == "tool_result" }
        for block in blocks {
            switch block["type"] as? String {
            case "tool_result":
                sawResult = true
                guard let id = block["tool_use_id"] as? String else { continue }
                // The row's toolUseResult describes its result only when
                // the row carries just one.
                let details = results.count == 1 ? entry["toolUseResult"] : nil
                self.results[id] = ClaudeTools.result(name: toolNames[id], block: block, entry: details)
            case "text": texts.append(block["text"] as? String ?? "")
            case "image": texts.append("[Image]")
            default: continue
            }
        }
        let text = texts.joined(separator: "\n")
        let pieces = text.isEmpty ? [] : userText(text, entry: entry, origin: origin).map { [$0] } ?? []
        return (pieces, sawResult && pieces.isEmpty)
    }

    /// What a user row's text is: a prompt, a notice, or the agent's
    /// context (nil).
    /// The row's own fields say what it is when it has them (`turnOrigin`,
    /// `origin.kind`): a prompt the user typed stays a prompt even if it
    /// quotes an envelope. Only rows without them (older versions) are
    /// told apart by their text.
    private func userText(_ text: String, entry: [String: Any], origin: String?) -> Piece? {
        if entry["isCompactSummary"] as? Bool == true { return nil }
        let turn = entry["turnOrigin"] as? String
        let meta = entry["isMeta"] as? Bool == true
        // "sdk": a prompt given to `claude -p` (measured on 2.1.346).
        if turn == "human" || turn == "sdk", !meta { return prompt(text) }
        if origin == "task-notification" || turn == "task_notification" { return taskNotice(text) }
        if origin == "peer" { return handbackNotice(entry) }
        if turn != nil || origin != nil || meta {
            return text.hasPrefix("[Request interrupted by user") && !meta ? .notice("Interrupted") : nil
        }
        // Rows without turnOrigin or origin.
        if text.hasPrefix("<task-notification>") { return taskNotice(text) }
        if text.hasPrefix("Another Claude session sent a message:"), text.contains("<agent-message ") {
            return handbackNotice(entry)
        }
        if text.hasPrefix("[Request interrupted by user") { return .notice("Interrupted") }
        // Slash-command echoes and the like are tagged text.
        if Self.isEnvelope(text) { return nil }
        return prompt(text)
    }

    private func prompt(_ text: String) -> Piece {
        .prompt(TranscriptText.cut(TranscriptText.prose(text), limit: Self.promptLimit))
    }

    private func taskNotice(_ text: String) -> Piece {
        let summary = Self.tag("summary", in: text)
        return .notice(TranscriptText.cut(TranscriptText.prose(summary ?? "A background task finished"),
                                          limit: Self.noticeLimit))
    }

    private func handbackNotice(_ entry: [String: Any]) -> Piece {
        let report = ((entry["origin"] as? [String: Any])?["handbackReportText"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let notice = report.isEmpty ? "A background agent reported back" : "A background agent reported back:\n\(report)"
        return .notice(TranscriptText.cut(TranscriptText.prose(notice), limit: Self.noticeLimit))
    }

    private func assistant(_ entry: [String: Any]) -> [Piece] {
        let message = entry["message"] as? [String: Any]
        guard let blocks = message?["content"] as? [[String: Any]] else { return [] }
        if message?["model"] as? String == "<synthetic>" {
            // Written by Claude Code, not the model: an API error is worth
            // a notice; the rest (the "No response requested." it fills in
            // after an interrupted turn when resuming) isn't anything said.
            guard entry["isApiErrorMessage"] as? Bool == true else { return [] }
            let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return [.notice(TranscriptText.cut(TranscriptText.prose(text.isEmpty ? "API error" : text),
                                               limit: Self.noticeLimit))]
        }
        return blocks.compactMap { block in
            switch block["type"] as? String {
            case "text":
                let text = block["text"] as? String ?? ""
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return .text(TranscriptText.cut(TranscriptText.prose(text), limit: Self.textLimit))
            case "thinking", "redacted_thinking":
                return .thinking
            case "tool_use":
                guard let id = block["id"] as? String, let name = block["name"] as? String else { return nil }
                toolNames[id] = name
                return .tool(id: id, call: ClaudeTools.call(name: name, input: block["input"] as? [String: Any] ?? [:]))
            default:
                return nil
            }
        }
    }

    /// A prompt typed while the agent worked, delivered into the turn.
    private func queuedPrompt(_ attachment: [String: Any]?) -> String? {
        guard let attachment, attachment["type"] as? String == "queued_command",
              attachment["humanTurn"] as? Bool != false,
              (attachment["commandMode"] as? String).map({ $0 == "prompt" }) ?? true
        else { return nil }
        let text: String
        if let prompt = attachment["prompt"] as? String {
            text = prompt
        } else if let blocks = attachment["prompt"] as? [[String: Any]] {
            text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
        } else {
            return nil
        }
        guard !text.isEmpty else { return nil }
        return TranscriptText.cut(TranscriptText.prose(text), limit: Self.promptLimit)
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

    /// About how many bytes the item takes on the wire.
    static func size(of item: Link.Agent.Item) -> Int {
        let clipped = { (text: Link.Agent.Clipped?) in (text?.head.utf8.count ?? 0) + (text?.tail?.utf8.count ?? 0) }
        let base = 40 + item.id.utf8.count
        switch item.content {
        case .prompt(let text), .text(let text), .notice(let text): return base + text.utf8.count
        case .thinking, .unknown: return base
        case .tool(let tool):
            let diff = tool.diff?.reduce(0) { $0 + $1.lines.reduce(0) { $0 + $1.utf8.count + 3 } } ?? 0
            return base + tool.summary.utf8.count + (tool.purpose?.utf8.count ?? 0)
                + clipped(tool.detail) + clipped(tool.output) + diff
        }
    }

    private static let envelopes = [
        "<command-name>", "<command-message>", "<command-args>", "<local-command-", "<system-reminder>",
        "<bash-input>", "<bash-stdout>", "<bash-stderr>", "<user-memory-input>",
    ]

    private static func isEnvelope(_ text: String) -> Bool {
        let start = text.drop { $0.isWhitespace }
        return envelopes.contains { start.hasPrefix($0) }
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        let inner = text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }
}
