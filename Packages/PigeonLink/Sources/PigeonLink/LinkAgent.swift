import Foundation

/// A coding-agent session (Claude Code, Codex, pi in a Mac tab) as the
/// phone's native view of it: the conversation (prompts and final
/// replies), what the agent is doing, and what it waits for — approvals,
/// questions, plans — plus the actions the phone may take on it.
///
/// The phone watches one tab at a time (`Control.watch`). The Mac answers
/// with a full `Update` (`reset`), then sends only what changed: the
/// status, and exchanges that are new or changed. The state is small and
/// the connection is reliable and ordered, so a reconnecting phone just
/// watches again and gets a full update — no sequence numbers to resume.
///
/// Everything shown to the person deciding about an approval (`Request`)
/// was made visible on the Mac first (control and format characters
/// spelled out), and is never truncated: what is shown is what gets
/// approved. Question answers go back by position (`Pick`), never by the
/// question text, so the phone can't answer a question that wasn't asked.
extension Link {
    public enum Agent {
        public enum State: String, Codable, Equatable, Sendable {
            case idle
            case working
            case awaitingApproval = "awaiting_approval"
            case needsInput = "needs_input"
            case ended
        }

        /// One prompt and the agent's final reply to it. `id` is stable for
        /// the session (the Mac keeps the last 20).
        public struct Exchange: Codable, Equatable, Sendable, Identifiable {
            public var id: Int
            public var prompt: String?
            public var reply: String?
            /// Seconds the turn took, once it finished.
            public var duration: Double?
            public var finished: Bool

            public init(id: Int, prompt: String?, reply: String?, duration: Double?, finished: Bool) {
                self.id = id; self.prompt = prompt; self.reply = reply
                self.duration = duration; self.finished = finished
            }
        }

        public struct Status: Codable, Equatable, Sendable {
            /// "claude-code" / "codex" / "pi"; nil when no agent reported
            /// from the tab.
            public var source: String?
            public var state: State?
            /// What the agent's own prompt asks, while it waits on it (to be
            /// answered in the terminal).
            public var attention: String?
            /// Seconds the current turn has run, when the Mac sent this
            /// (the phone counts on from when it arrived: the two clocks
            /// needn't agree).
            public var workingFor: Double?
            public var requests: [Request]

            public init(source: String? = nil, state: State? = nil, attention: String? = nil,
                        workingFor: Double? = nil, requests: [Request] = []) {
                self.source = source; self.state = state; self.attention = attention
                self.workingFor = workingFor; self.requests = requests
            }
        }

        /// An approval, question or plan the agent is blocked on.
        public struct Request: Codable, Equatable, Sendable, Identifiable {
            public enum Kind: String, Codable, Sendable { case tool, questions, plan }

            public var id: String
            public var tool: String
            public var kind: Kind
            /// The model's one-line description, when the host sent one.
            public var description: String?
            /// Everything the tool would run with, in full (for a question
            /// or plan: the whole form / plan as text).
            public var input: String
            /// A plain Allow would be ignored (a question or plan Pigeon
            /// couldn't read as such): answer in the terminal, or deny.
            public var allowIgnored: Bool
            public var questions: [Question]?
            public var plan: Plan?

            public init(id: String, tool: String, kind: Kind, description: String?, input: String,
                        allowIgnored: Bool, questions: [Question]? = nil, plan: Plan? = nil) {
                self.id = id; self.tool = tool; self.kind = kind; self.description = description
                self.input = input; self.allowIgnored = allowIgnored
                self.questions = questions; self.plan = plan
            }
        }

        public struct Question: Codable, Equatable, Sendable {
            public var text: String
            public var header: String?
            /// Fields this version of Pigeon doesn't know, shown as given.
            public var notes: [String]
            public var input: Input

            public init(text: String, header: String?, notes: [String], input: Input) {
                self.text = text; self.header = header; self.notes = notes; self.input = input
            }
        }

        public enum Input: Codable, Equatable, Sendable {
            case choice(options: [Option], multiSelect: Bool)
            case text(placeholder: String?)
            case number(min: Double, max: Double, step: Double?, initial: Double?, unit: String?)
        }

        public struct Option: Codable, Equatable, Sendable {
            public var label: String
            public var description: String?
            /// Mockup/code to compare options by.
            public var preview: String?
            public var notes: [String]

            public init(label: String, description: String?, preview: String?, notes: [String]) {
                self.label = label; self.description = description; self.preview = preview; self.notes = notes
            }
        }

        public struct Plan: Codable, Equatable, Sendable {
            public var markdown: String?
            public var filePath: String?
            /// Deprecated by Claude Code but part of what approving echoes
            /// back, so shown.
            public var allowedPrompts: String?

            public init(markdown: String?, filePath: String?, allowedPrompts: String?) {
                self.markdown = markdown; self.filePath = filePath; self.allowedPrompts = allowedPrompts
            }
        }

        /// What changed in a watched tab's session.
        public struct Update: Codable, Equatable, Sendable {
            public var tab: String
            /// The phone's view is replaced, not patched: the first update
            /// of a watch.
            public var reset: Bool
            public var status: Status
            /// New or changed exchanges.
            public var exchanges: [Exchange]
            /// Exchanges below this id were dropped on the Mac.
            public var firstID: Int?
            /// The transcript timeline's change; nil when it didn't change
            /// (or the Mac reads no transcript for this agent). An empty
            /// `order` clears it.
            public var timeline: Timeline?

            public init(tab: String, reset: Bool, status: Status, exchanges: [Exchange], firstID: Int?,
                        timeline: Timeline? = nil) {
                self.tab = tab; self.reset = reset; self.status = status
                self.exchanges = exchanges; self.firstID = firstID; self.timeline = timeline
            }
        }

        /// One question's answer: options by index, and/or the user's own
        /// words (`custom`, used when `useCustom`). For text and number
        /// questions the answer is `custom`.
        public struct Pick: Codable, Equatable, Sendable {
            public var options: [Int]
            public var custom: String
            public var useCustom: Bool

            public init(options: [Int] = [], custom: String = "", useCustom: Bool = false) {
                self.options = options; self.custom = custom; self.useCustom = useCustom
            }
        }

        public enum Decision: Codable, Equatable, Sendable {
            case allow
            case deny(reason: String?)
            /// One pick per question, in order.
            case answer([Pick])
        }

        public enum Action: Codable, Equatable, Sendable {
            /// Type a message into the agent and press Enter (the Mac checks
            /// the agent is in front and nothing waits for an answer).
            case send(tab: String, text: String)
            /// Esc: interrupt the current turn.
            case interrupt(tab: String)
            case decide(request: String, decision: Decision)
        }

        /// A watched tab's session as the phone has assembled it.
        public struct View: Equatable, Sendable {
            public var status = Status()
            public var exchanges: [Exchange] = []
            /// The transcript timeline, oldest first; empty when the Mac
            /// sends none (show `exchanges` then).
            public private(set) var timeline: [Item] = []
            /// The transcript holds older items than `timeline`.
            public private(set) var timelineHasOlder = false
            /// When the last update arrived (phone clock), for counting on
            /// from `status.workingFor`.
            public var receivedAt = Date.distantPast

            public init() {}

            public mutating func apply(_ update: Update, at now: Date = Date()) {
                if update.reset { exchanges = []; timeline = []; timelineHasOlder = false }
                if let change = update.timeline { apply(change) }
                status = update.status
                receivedAt = now
                for exchange in update.exchanges {
                    if let index = exchanges.firstIndex(where: { $0.id == exchange.id }) {
                        exchanges[index] = exchange
                    } else {
                        exchanges.append(exchange)
                    }
                }
                if let first = update.firstID { exchanges.removeAll { $0.id < first } }
                exchanges.sort { $0.id < $1.id }
            }

            private mutating func apply(_ change: Timeline) {
                var items = Dictionary(timeline.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                for item in change.items { items[item.id] = item }
                // An id in the order the phone has no item for, or one given
                // twice, can only come from a broken Mac: left out rather
                // than shown empty (or breaking the list's identity).
                var seen = Set<String>()
                timeline = change.order.compactMap { id in seen.insert(id).inserted ? items[id] : nil }
                timelineHasOlder = change.hasOlder
            }

            /// Seconds the current turn has run, at `now`.
            public func workingFor(at now: Date = Date()) -> Double? {
                status.workingFor.map { $0 + max(0, now.timeIntervalSince(receivedAt)) }
            }
        }
    }
}
