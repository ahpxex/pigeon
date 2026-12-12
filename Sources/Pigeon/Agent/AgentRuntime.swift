import Foundation

/// The agent loop, shaped after Pi's agent-loop but sized for Pigeon's
/// micro-task scope: stream an assistant turn, execute requested tools
/// sequentially, feed results back, repeat until the model stops asking
/// for tools. No round cap — stopping is the user's call (Ctrl+C drops
/// the stream, which cancels the loop).
enum AgentRuntime {
    struct RunConfig {
        var baseURL: String
        var apiKey: String
        var model: String
        var prompt: String
        var cwd: String
        /// Prior exchanges in this tab's conversation, oldest first
        /// (alternating user/assistant messages).
        var history: [AgentMessage] = []
        /// What the user currently sees in the terminal (trimmed tail of
        /// the screen), so "what does this error mean" just works.
        var screenContext: String? = nil
        /// Asks the user to approve one destructive tool call:
        /// (natural-language message, literal command). nil (no way to
        /// ask) means deny.
        var confirm: (@Sendable (String, String) async -> Bool)? = nil
    }

    static func run(_ config: RunConfig) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task {
                await loop(config, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func systemPrompt(cwd: String, screen: String?) -> String {
        var prompt = """
        You are Pigeon, a lightweight agent built into the user's \
        terminal. Help with whatever is at hand: inspect directories and \
        files, explain errors and command output, check ports and \
        processes, do file operations. Act immediately and keep answers \
        short.

        Rules:
        - Reply in the user's language.
        - Simple markdown is rendered with terminal styling: **bold**, \
        *italic*, `inline code`, fenced code blocks, lists, headings, \
        [links](url). Use it when it helps readability. No tables — they \
        are not rendered.
        - Prefer one tool call that answers the question over asking the \
        user anything.
        - File changes: use mutating tools only when the user asked for a \
        change. Reversible operations (move, copy, create, trash, git \
        add/commit, git fetch/pull/clone) run immediately. To delete, \
        ALWAYS prefer `trash` over rm — it's recoverable and needs no \
        confirmation. Calls that delete, overwrite, discard uncommitted \
        work, publish (git push), or write outside the working directory \
        or into hidden paths prompt the user: always set `intent` to one \
        short sentence in the user's language saying exactly what \
        happens. If the user declines, stop and acknowledge — never retry.
        - Keep the final answer under ~15 lines.

        Context: working directory is \(cwd), OS is macOS.
        """
        if let screen, !screen.isEmpty {
            prompt += """


            The user's terminal screen right now (oldest line first — the \
            question they just typed is the last prompt line; anything \
            they refer to, like "this error", is probably here):
            \(screen)
            """
        }
        return prompt
    }

    private static func loop(
        _ config: RunConfig,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async {
        var messages: [AgentMessage] =
            [.system(systemPrompt(cwd: config.cwd, screen: config.screenContext))]
            + config.history
            + [.user(config.prompt)]
        let tools = BuiltinTools.all

        while true {
            if Task.isCancelled {
                continuation.yield(.finished(.aborted, message: nil))
                return
            }

            var completed: (text: String?, toolCalls: [ToolCallRequest], finishReason: String?)? = nil
            let stream = ChatStreamClient.stream(.init(
                baseURL: config.baseURL,
                apiKey: config.apiKey,
                model: config.model,
                messages: messages,
                tools: tools.map(\.spec)))

            for await event in stream {
                switch event {
                case .textDelta(let piece):
                    continuation.yield(.textDelta(piece))
                case .completed(let text, let toolCalls, let finishReason):
                    completed = (text, toolCalls, finishReason)
                case .failed(let message):
                    continuation.yield(.finished(.error, message: message))
                    return
                case .aborted:
                    continuation.yield(.finished(.aborted, message: nil))
                    return
                }
            }

            guard let turn = completed else {
                continuation.yield(.finished(.error, message: "stream ended without completion"))
                return
            }

            // A turn the provider stopped early is not an answer to act on:
            // cut-off tool calls may parse yet be incomplete (a pipeline
            // missing its last stage), and the user should know the text
            // ends mid-way.
            switch turn.finishReason {
            case "length":
                continuation.yield(.finished(.error, message: turn.toolCalls.isEmpty
                    ? "the answer was cut off at the model's output limit"
                    : "the model's output limit cut off its tool call; nothing was run"))
                return
            case "content_filter":
                continuation.yield(.finished(.error, message: "the provider's content filter stopped the answer"))
                return
            default:
                break
            }

            if turn.toolCalls.isEmpty {
                continuation.yield(.finished(.done, message: nil))
                return
            }

            messages.append(.assistant(turn.text, toolCalls: turn.toolCalls))

            // Sequential tool execution: micro-tasks rarely need more than
            // one call, and ordering keeps terminal output readable.
            for call in turn.toolCalls {
                let result = await execute(call, config: config, continuation: continuation)
                messages.append(.toolResult(callID: call.id, result.output))
            }
        }
    }

    private static func execute(
        _ call: ToolCallRequest,
        config: RunConfig,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async -> AgentToolResult {
        guard let tool = BuiltinTools.tool(named: call.function.name) else {
            let result = AgentToolResult(
                ok: false,
                output: "unknown tool: \(call.function.name)",
                display: call.function.name)
            continuation.yield(.toolEnd(name: call.function.name, ok: false, summary: result.display))
            return result
        }

        // Empty arguments are a valid "no arguments" call; anything else
        // must be a JSON object. A truncated stream (finish_reason
        // "length") leaves half an object — never run a tool on a guess.
        let rawArguments = call.function.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments: [String: Any]
        if rawArguments.isEmpty {
            arguments = [:]
        } else if let parsed = (try? JSONSerialization.jsonObject(with: Data(rawArguments.utf8))) as? [String: Any] {
            arguments = parsed
        } else {
            let result = AgentToolResult(
                ok: false,
                output: "tool arguments were not a valid JSON object (possibly cut off); nothing was run",
                display: "\(call.function.name): invalid arguments")
            continuation.yield(.toolEnd(name: call.function.name, ok: false, summary: result.display))
            return result
        }
        let summary = toolSummary(name: call.function.name, arguments: arguments)

        // Permission gate: reversible calls run freely; a destructive
        // call (the tool decides per invocation) needs an explicit yes,
        // asked in natural language. No way to ask means no.
        if let request = tool.confirmationRequest(arguments: arguments, cwd: config.cwd) {
            let allowed = await config.confirm?(request.message, request.command) ?? false
            if !allowed {
                let result = AgentToolResult(
                    ok: false,
                    output: "the user declined this action; do not retry it — "
                        + "acknowledge and adjust",
                    display: "declined: \(request.command)")
                continuation.yield(.toolEnd(name: call.function.name, ok: false, summary: result.display))
                return result
            }
        }

        continuation.yield(.toolStart(name: call.function.name, summary: summary))

        let result = await tool.execute(arguments: arguments, cwd: config.cwd)
        continuation.yield(.toolEnd(name: call.function.name, ok: result.ok, summary: result.display))
        return result
    }

    /// Short human label for a tool call, from whichever arg carries the
    /// intent.
    private static func toolSummary(name: String, arguments: [String: Any]) -> String {
        if let pipeline = arguments["pipeline"] as? [[String]] {
            return pipeline.map { $0.joined(separator: " ") }.joined(separator: " | ")
        }
        if let paths = arguments["paths"] as? [String] {
            return paths.joined(separator: " ")
        }
        if let path = arguments["path"] as? String { return path }
        // Path-taking tools default to the working directory.
        if name == "list_dir" { return "." }
        return name
    }
}
