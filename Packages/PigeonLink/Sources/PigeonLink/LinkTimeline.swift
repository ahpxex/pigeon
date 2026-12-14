import Foundation

/// The agent's work as the phone shows it natively: what the user asked,
/// what the agent said, the tools it ran and what they returned — read on
/// the Mac from the agent's own transcript (Claude Code's JSONL, …) and
/// sent in a form that names no agent, so each agent the Mac learns to
/// read shows up on the phone without the phone changing.
///
/// The Mac keeps a window of the latest items. An update carries the
/// window's order (item ids, oldest first) and the items that are new or
/// changed (a tool's result arrives after the call); items that left the
/// order are gone — scrolled out of the window, or rewound away by the
/// user. Kinds this version doesn't know decode as `.unknown`, so a newer
/// Mac never breaks an older phone's update.
///
/// Text here is shown as text, never interpreted: commands, paths and
/// outputs had their control and format characters spelled out on the
/// Mac; anything long was cut there, and says how much (`Clipped`).
extension Link.Agent {
    public struct Item: Codable, Equatable, Sendable, Identifiable {
        /// Stable for the session (the transcript's entry id).
        public var id: String
        public var content: Content

        public init(id: String, content: Content) {
            self.id = id; self.content = content
        }
    }

    public enum Content: Equatable, Sendable {
        /// Something the user asked (typed, or queued while the agent
        /// worked).
        case prompt(String)
        /// What the agent said: Markdown.
        case text(String)
        /// The agent thought (what it thought isn't recorded).
        case thinking
        case tool(Tool)
        /// Something that happened in the session that isn't a message: a
        /// background task finished, the conversation was compacted, the
        /// turn was interrupted.
        case notice(String)
        /// A kind of item this version doesn't know.
        case unknown
    }

    public struct Tool: Codable, Equatable, Sendable {
        public enum Status: String, Codable, Sendable { case running, done, failed }

        /// The tool's name as the agent calls it ("Bash", "Edit", …).
        public var name: String
        /// One line: the command, the file, the pattern.
        public var summary: String
        /// What the agent said the call is for, when it did.
        public var purpose: String?
        /// The whole input, when the summary isn't all of it.
        public var detail: Clipped?
        public var status: Status
        public var output: Clipped?
        /// What an edit changed, as unified-diff hunks.
        public var diff: [Hunk]?

        public init(name: String, summary: String, purpose: String? = nil, detail: Clipped? = nil,
                    status: Status, output: Clipped? = nil, diff: [Hunk]? = nil) {
            self.name = name; self.summary = summary; self.purpose = purpose; self.detail = detail
            self.status = status; self.output = output; self.diff = diff
        }
    }

    /// Text that may have been cut: `head`, then `omitted` characters left
    /// out, then `tail`.
    public struct Clipped: Codable, Equatable, Sendable {
        public var head: String
        public var tail: String?
        public var omitted: Int

        public init(head: String, tail: String? = nil, omitted: Int = 0) {
            self.head = head; self.tail = tail; self.omitted = omitted
        }
    }

    /// One unified-diff hunk: lines start with " ", "+" or "-".
    public struct Hunk: Codable, Equatable, Sendable {
        public var oldStart: Int
        public var newStart: Int
        public var lines: [String]
        /// Lines left out at the end.
        public var omitted: Int

        public init(oldStart: Int, newStart: Int, lines: [String], omitted: Int = 0) {
            self.oldStart = oldStart; self.newStart = newStart; self.lines = lines; self.omitted = omitted
        }
    }

    /// A change to the phone's timeline (see the extension's comment).
    public struct Timeline: Codable, Equatable, Sendable {
        /// The window, oldest first.
        public var order: [String]
        /// Items new or changed since the last update; all of them when
        /// the update resets the view.
        public var items: [Item]
        /// The transcript holds older items than the window.
        public var hasOlder: Bool

        public init(order: [String], items: [Item], hasOlder: Bool) {
            self.order = order; self.items = items; self.hasOlder = hasOlder
        }
    }
}

extension Link.Agent.Content: Codable {
    private enum Key: String, CodingKey { case t, text, tool }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        switch try c.decode(String.self, forKey: .t) {
        case "prompt": self = .prompt(try c.decode(String.self, forKey: .text))
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "thinking": self = .thinking
        case "tool": self = .tool(try c.decode(Link.Agent.Tool.self, forKey: .tool))
        case "notice": self = .notice(try c.decode(String.self, forKey: .text))
        default: self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .prompt(let text): try c.encode("prompt", forKey: .t); try c.encode(text, forKey: .text)
        case .text(let text): try c.encode("text", forKey: .t); try c.encode(text, forKey: .text)
        case .thinking: try c.encode("thinking", forKey: .t)
        case .tool(let tool): try c.encode("tool", forKey: .t); try c.encode(tool, forKey: .tool)
        case .notice(let text): try c.encode("notice", forKey: .t); try c.encode(text, forKey: .text)
        case .unknown: try c.encode("unknown", forKey: .t)
        }
    }
}
