import Foundation

/// Streaming client for OpenAI-compatible /chat/completions endpoints —
/// DeepSeek is the first-class target, but anything speaking the same
/// protocol works (that's every custom provider Pigeon supports).
///
/// Contract (borrowed from Pi's StreamFn): this NEVER throws. Request,
/// network, and protocol failures are all encoded as a `.failed` event
/// (cancellation as `.aborted`) so consumers only ever handle one shape.
enum ChatStreamClient {
    enum Event {
        case textDelta(String)
        /// Terminal event: full accumulated assistant turn.
        case completed(text: String?, toolCalls: [ToolCallRequest], finishReason: String?)
        case failed(String)
        /// The consuming task was cancelled (the user hit Ctrl+C).
        case aborted
    }

    struct Request {
        var baseURL: String
        var apiKey: String
        var model: String
        var messages: [AgentMessage]
        var tools: [AgentToolSpec]
    }

    static func stream(_ request: Request) -> AsyncStream<Event> {
        AsyncStream { continuation in
            let task = Task {
                await run(request, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func run(
        _ request: Request,
        continuation: AsyncStream<Event>.Continuation
    ) async {
        guard let base = URL(string: request.baseURL) else {
            continuation.yield(.failed("invalid base URL: \(request.baseURL)"))
            return
        }

        var urlRequest = URLRequest(url: base.appendingPathComponent("chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("Bearer \(request.apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.timeoutInterval = 120

        do {
            var body: [String: Any] = [
                "model": request.model,
                "stream": true,
                "messages": try JSONSerialization.jsonObject(
                    with: JSONEncoder().encode(request.messages)),
            ]
            if !request.tools.isEmpty {
                body["tools"] = request.tools.map { $0.wireFormat }
            }
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            continuation.yield(.failed("failed to encode request: \(error.localizedDescription)"))
            return
        }

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                // Bounded by bytes: an error body can be one huge line
                // (OpenRouter lists every upstream attempt).
                var body = Data()
                for try await byte in bytes {
                    body.append(byte)
                    if body.count >= 64 * 1024 { break }
                }
                continuation.yield(.failed("HTTP \(http.statusCode): \(errorDetail(body))"))
                return
            }

            var text = ""
            var sawText = false
            var toolAccumulators: [Int: (id: String, name: String, arguments: String)] = [:]
            var finishReason: String? = nil

            for try await line in bytes.lines {
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }
                // Providers (OpenRouter, DeepSeek under load) report
                // failures inside a 200 stream; skipping them ended the
                // turn as an empty answer.
                if let error = json["error"], !(error is NSNull) {
                    continuation.yield(.failed("provider error: \(streamErrorMessage(error))"))
                    return
                }
                guard let choice = (json["choices"] as? [[String: Any]])?.first else { continue }

                if let reason = choice["finish_reason"] as? String {
                    finishReason = reason
                }
                guard let delta = choice["delta"] as? [String: Any] else { continue }

                if let piece = delta["content"] as? String, !piece.isEmpty {
                    text += piece
                    sawText = true
                    continuation.yield(.textDelta(piece))
                }

                for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                    let index = call["index"] as? Int ?? 0
                    var accumulator = toolAccumulators[index] ?? (id: "", name: "", arguments: "")
                    if let id = call["id"] as? String { accumulator.id = id }
                    if let function = call["function"] as? [String: Any] {
                        if let name = function["name"] as? String { accumulator.name += name }
                        if let args = function["arguments"] as? String { accumulator.arguments += args }
                    }
                    toolAccumulators[index] = accumulator
                }
            }

            let toolCalls = toolAccumulators.sorted { $0.key < $1.key }.map { _, accumulated in
                ToolCallRequest(
                    id: accumulated.id.isEmpty ? UUID().uuidString : accumulated.id,
                    function: .init(name: accumulated.name, arguments: accumulated.arguments))
            }
            continuation.yield(.completed(
                text: sawText ? text : nil,
                toolCalls: toolCalls,
                finishReason: finishReason))
        } catch {
            // Task cancellation surfaces from URLSession as
            // URLError.cancelled, not CancellationError.
            if Task.isCancelled || error is CancellationError
                || (error as? URLError)?.code == .cancelled {
                continuation.yield(.aborted)
            } else {
                continuation.yield(.failed(error.localizedDescription))
            }
        }
    }

    /// What a person needs from an HTTP error body: the provider's own
    /// message when it is the usual `{"error": {"message": …}}`, else
    /// the start of the body.
    private static func errorDetail(_ body: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let error = json["error"], !(error is NSNull) {
            return streamErrorMessage(error)
        }
        let text = String(decoding: body, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }

    /// `{"error": {"message": …, "code": …}}` or a bare string.
    private static func streamErrorMessage(_ error: Any) -> String {
        if let object = error as? [String: Any] {
            let message = object["message"] as? String ?? "unknown error"
            if let code = object["code"] { return "\(message) (\(code))" }
            return message
        }
        return (error as? String) ?? String(describing: error)
    }
}
