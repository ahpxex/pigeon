import Foundation
import Network
import Security

/// Always-on localhost server that shell hooks talk to: the zsh
/// command_not_found_handler POSTs the natural-language line here and
/// streams the agent's answer straight back into the pty.
///
/// Protocol:
///   POST /ask
///     Headers:
///       Authorization: Bearer <per-launch token>   (required)
///       Host: 127.0.0.1:<port>                       (validated)
///       X-Pigeon-Cwd: <working directory>
///     Body: raw prompt text (no JSON — avoids shell quoting pain)
///     Response: chunked plain text, ANSI-colored for terminal display.
///       A mutating tool call suspends the stream and emits one line
///         \u{01}PIGEON_CONFIRM\u{01}<id>\u{01}<action summary>
///       and the agent waits (120 s, then auto-deny) for:
///   POST /confirm   (same auth rules)
///     Body: {"id": "...", "allow": true|false}
///   POST /activity, POST /permission   (same auth rules)
///     Coding-agent hooks (see ActivityHooks, AgentServer+Hooks).
///
/// The bind is 127.0.0.1-only, but that alone is not a trust boundary:
/// any local process — including a browser tab via a simple POST, or a
/// DNS-rebinding page — can reach it. So every request must carry the
/// per-launch bearer token (exported to the shell as PIGEON_AGENT_TOKEN,
/// never guessable by a web origin), present an exact loopback Host, and
/// carry no browser Origin. Together these close the browser and
/// cross-process vectors.
final class AgentServer {
    static let shared = AgentServer()

    /// The bound port (0 if the server couldn't start). Reading it starts
    /// the server if needed — surfaces may be created before
    /// applicationDidFinishLaunching.
    var port: UInt16 {
        start()
        return boundPort
    }

    /// Per-launch secret the shell hook must present. Regenerated every
    /// process start, held only in memory.
    private(set) lazy var token: String = {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }()

    private var boundPort: UInt16 = 0
    private var listener: NWListener?
    /// When the last start attempt failed. `port` is read for every new
    /// surface, and a failed attempt can block up to 5 s: retry at most
    /// this often instead of stalling each new tab.
    private var lastFailure: Date?
    private static let retryInterval: TimeInterval = 30
    private let queue = DispatchQueue(label: "pigeon.agent-server")

    private init() {}

    func start() {
        guard listener == nil else { return }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < Self.retryInterval { return }
        listen(on: .any)
    }

    /// `port`: .any for a new port; a listener that failed after it was up
    /// comes back on the port it had, which every surface's environment
    /// already carries.
    private func listen(on port: NWEndpoint.Port) {
        // Port 0: the kernel assigns a free ephemeral port. The port is
        // injected into each surface's environment, so nothing needs it
        // to be predictable — and a fixed range would collide when
        // several Pigeon instances run side by side (production + dev).
        // A fixed-port bind conflict is especially treacherous with
        // NWListener: creation succeeds and only the post-start state
        // callback reports the failure, so a naive scan "binds" a port
        // another instance owns and traffic silently crosses instances.
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        guard let listener = try? NWListener(using: params) else {
            Ghostty.logger.error("agent server: failed to create listener")
            lastFailure = Date()
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            LocalHTTP.receiveRequest(
                on: connection, maxBodyBytes: Self.maxBodyBytes, queue: self.queue
            ) { [weak self] request in
                self?.handle(request, connection: connection)
            }
        }
        // Wait for the bind to actually complete: boundPort is read (and
        // handed to the first surface's environment) immediately after
        // start() returns, so returning before .ready would hand out 0.
        let settled = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        _ = settled.wait(timeout: .now() + 5)
        listener.stateUpdateHandler = nil
        guard case .ready = listener.state, let bound = listener.port else {
            Ghostty.logger.error("agent server: bind failed state=\(String(describing: listener.state))")
            listener.cancel()
            self.listener = nil
            lastFailure = Date()
            return
        }
        lastFailure = nil
        boundPort = bound.rawValue
        Ghostty.logger.info("agent server on 127.0.0.1:\(bound.rawValue)")
        // A listener can fail long after it was up. Unwatched, the hooks of
        // every tab would then fail silently (the reporter never breaks
        // the agent) until Pigeon restarts.
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case .failed(let error) = state else { return }
            DispatchQueue.main.async {
                guard let self, let listener, self.listener === listener else { return }
                Ghostty.logger.error("agent server: listener failed (\(String(describing: error), privacy: .public)), listening again on \(bound.rawValue)")
                listener.cancel()
                self.listener = nil
                self.listen(on: bound)
                if self.listener == nil {
                    // The port is gone: new tabs get a new one (after the
                    // retry interval); tabs already open can't report.
                    self.boundPort = 0
                }
            }
        }
    }

    // MARK: Requests

    static let maxBodyBytes = 512 * 1024

    private func handle(_ request: LocalHTTP.Request, connection: NWConnection) {
        // Auth + anti-rebinding + anti-CSRF, before touching the body.
        guard isAuthorized(request) else {
            respond(connection, status: 403)
            return
        }
        if request.method == "POST", request.path == "/confirm" {
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let id = json["id"] as? String,
                  let allow = json["allow"] as? Bool
            else {
                respond(connection, status: 400)
                return
            }
            Task { @MainActor in
                ConfirmationBroker.shared.resolve(id: id, allow: allow)
            }
            respond(connection, status: 200)
            return
        }
        if request.method == "POST", handleHookRequest(request, connection: connection) {
            return
        }
        guard request.method == "POST", request.path == "/ask" else {
            respond(connection, status: 404)
            return
        }
        let prompt = String(data: request.body, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !prompt.isEmpty else {
            respond(connection, status: 400)
            return
        }
        let cwd = request.headers["x-pigeon-cwd"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let surfaceID = request.headers["x-pigeon-surface"]

        connection.send(
            content: LocalHTTP.chunkedHead(contentType: "text/plain; charset=utf-8"),
            completion: .contentProcessed { _ in })

        // The run lives exactly as long as the client listens. Ctrl+C in
        // the shell kills the hook's curl, which closes the connection;
        // that must stop the model loop and any tool still running, not
        // just the output.
        let run = Task { @MainActor in
            await self.streamAgent(
                prompt: prompt, cwd: cwd, surfaceID: surfaceID, connection: connection)
        }
        cancelOnDisconnect(connection, run)
    }

    /// The request is fully read and the client sends nothing more, so a
    /// receive completing at all (EOF or error) means it went away; so
    /// does the connection failing. Either cancels the run.
    private func cancelOnDisconnect(_ connection: NWConnection, _ run: Task<Void, Never>) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: run.cancel()
            default: break
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil { run.cancel() }
        }
    }

    /// Trimmed tail of the surface's screen: enough for "this error right
    /// here", small enough to keep requests fast and cheap.
    @MainActor
    private func screenContext(surfaceID: String?) -> String? {
        guard let surfaceID, let tab = TabManager.tab(agentSurfaceID: surfaceID)
        else { return nil }
        let text = tab.surfaceView.screenTail(lines: 60, maxCharacters: 6_000)
        return text.isEmpty ? nil : text
    }

    @MainActor
    private func streamAgent(
        prompt: String, cwd: String, surfaceID: String?, connection: NWConnection
    ) async {
        let agent = AgentSettings.shared
        guard let provider = agent.activeProvider else {
            sendChunk(connection, "pigeon: no AI provider configured (Settings → Agent)\n")
            finishChunks(connection)
            return
        }
        let key = agent.apiKey(for: provider)
        guard !key.isEmpty else {
            sendChunk(connection, "pigeon: no API key for \(provider.name) (Settings → Agent)\n")
            finishChunks(connection)
            return
        }
        guard !provider.selectedModel.isEmpty else {
            sendChunk(connection, "pigeon: no model selected for \(provider.name) (Settings → Agent)\n")
            finishChunks(connection)
            return
        }

        // Markdown in the assistant text is rendered to ANSI as it
        // streams; the renderer is line-buffered, so flush its partial
        // line before interleaving any non-markdown output.
        let renderer = MarkdownANSIRenderer()
        func flushRenderer() {
            let tail = renderer.flush()
            if !tail.isEmpty { sendChunk(connection, tail + "\n") }
        }

        let events = AgentRuntime.run(.init(
            baseURL: provider.baseURL,
            apiKey: key,
            model: provider.selectedModel,
            prompt: prompt,
            cwd: cwd,
            history: surfaceID.map { ConversationMemory.shared.history(surface: $0) } ?? [],
            screenContext: screenContext(surfaceID: surfaceID),
            confirm: { [weak self] message, command in
                guard let self else { return false }
                return await self.requestConfirmation(
                    message: message,
                    command: command,
                    connection: connection,
                    flush: { await MainActor.run { flushRenderer() } })
            }))

        // Raw (pre-render) assistant text, kept for conversation memory.
        var answerText = ""

        for await event in events {
            switch event {
            case .textDelta(let piece):
                answerText += piece
                sendChunk(connection, renderer.feed(TerminalSafeText.text(piece)))
            case .toolStart(let name, let summary):
                flushRenderer()
                // Dim line so tool activity reads as machinery, not answer.
                sendChunk(connection, "\u{1B}[2m⏺ \(TerminalSafeText.line(name)): \(TerminalSafeText.line(summary))\u{1B}[0m\n")
            case .toolEnd(_, let ok, let summary):
                if !ok {
                    flushRenderer()
                    sendChunk(connection, "\u{1B}[2m✗ \(TerminalSafeText.line(summary))\u{1B}[0m\n")
                }
            case .finished(let reason, let message):
                // flushRenderer line-terminates everything sent so far;
                // add NOTHING after the answer — the shell prompt should
                // reconnect directly, like native command output.
                flushRenderer()
                switch reason {
                case .done:
                    if let surfaceID {
                        ConversationMemory.shared.append(
                            surface: surfaceID,
                            user: prompt,
                            assistant: answerText.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                case .aborted:
                    sendChunk(connection, "\u{1B}[2m(aborted)\u{1B}[0m\n")
                case .error:
                    sendChunk(connection, "\u{1B}[31mpigeon: \(TerminalSafeText.line(message ?? "error"))\u{1B}[0m\n")
                }
            }
        }
        finishChunks(connection)
    }

    /// Emit a confirmation request into the stream and wait for the
    /// shell hook to POST /confirm. The prompt line carries the natural-
    /// language message; the literal command goes first as a dim audit
    /// line. Timeout or cancellation (user hit Ctrl+C) counts as a deny.
    private func requestConfirmation(
        message: String,
        command: String,
        connection: NWConnection,
        flush: @escaping @Sendable () async -> Void
    ) async -> Bool {
        await flush()
        let id = UUID().uuidString
        sendChunk(connection, "\u{1B}[2m→ \(TerminalSafeText.line(command))\u{1B}[0m\n")
        sendChunk(connection, "\u{01}PIGEON_CONFIRM\u{01}\(id)\u{01}\(TerminalSafeText.line(message))\n")
        return await withTaskCancellationHandler {
            await ConfirmationBroker.shared.wait(id: id, timeout: 120)
        } onCancel: {
            Task { @MainActor in
                ConfirmationBroker.shared.resolve(id: id, allow: false)
            }
        }
    }

    /// Bearer token (constant-time compared) + exact loopback Host +
    /// absent browser Origin. A malicious web page cannot forge the
    /// token, cannot set Host, and cannot omit Origin on a cross-origin
    /// request — so it fails all three.
    private func isAuthorized(_ request: LocalHTTP.Request) -> Bool {
        guard let auth = request.headers["authorization"],
              auth.hasPrefix("Bearer "),
              constantTimeEquals(String(auth.dropFirst(7)), token)
        else { return false }

        let host = request.headers["host"] ?? ""
        let validHosts = ["127.0.0.1:\(boundPort)", "localhost:\(boundPort)"]
        guard validHosts.contains(host) else { return false }

        // Browsers attach Origin to cross-origin POSTs; our shell hook
        // never sends one. Any Origin at all is suspicious.
        if request.headers["origin"] != nil { return false }
        return true
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8), rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count { diff |= lhs[i] ^ rhs[i] }
        return diff == 0
    }

    // MARK: Low-level send helpers

    /// Bodiless response, then close.
    func respond(_ connection: NWConnection, status: Int) {
        LocalHTTP.send(LocalHTTP.Response(status: status), on: connection)
    }

    private func sendChunk(_ connection: NWConnection, _ text: String) {
        let data = Data(text.utf8)
        guard !data.isEmpty else { return }
        connection.send(content: LocalHTTP.chunk(data), completion: .contentProcessed { _ in })
    }

    private func finishChunks(_ connection: NWConnection) {
        connection.send(
            content: LocalHTTP.lastChunk,
            completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// Rendezvous between an agent run awaiting a user decision and the
/// /confirm request that carries it. Every id resolves exactly once:
/// first of user answer / timeout / cancellation wins.
@MainActor
final class ConfirmationBroker {
    static let shared = ConfirmationBroker()

    private struct Waiter {
        var continuation: CheckedContinuation<Bool, Never>
        var timeout: Task<Void, Never>
    }

    private var pending: [String: Waiter] = [:]

    private init() {}

    func wait(id: String, timeout: TimeInterval) async -> Bool {
        // A cancellation that landed before this hop to the main actor
        // fired its handler while nothing was registered yet.
        if Task.isCancelled { return false }
        return await withCheckedContinuation { continuation in
            let timer = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.resolve(id: id, allow: false)
            }
            pending[id] = Waiter(continuation: continuation, timeout: timer)
        }
    }

    func resolve(id: String, allow: Bool) {
        guard let waiter = pending.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: allow)
    }
}
