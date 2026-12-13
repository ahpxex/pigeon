import Foundation
import Network

/// Coding-agent hook endpoints on the agent server (same auth as /ask):
///
///   POST /activity
///     Headers: X-Pigeon-Surface: <surface id>
///     Body: the host's hook input JSON with event/source spliced in (see
///       ActivityHooks.reporterScript) — {"event": busy|idle|ping|attention,
///       "source": pi|claude-code|codex, prompt?, last_assistant_message?,
///       message?, ...}. busy/idle drive the tab spinner authoritatively;
///       the rest feeds AgentSessions. Returns an empty 200 (404 when the
///       surface is gone).
///
///   POST /permission
///     Headers: X-Pigeon-Surface: <surface id>
///     Body: a PermissionRequest hook input (tool_name, tool_input, ...).
///     With remote control off: an immediate empty 200 — the agent's own
///     prompt decides, exactly as without the hook. With it on: held in
///     PermissionBroker until decided, then the decision as the host's
///     hookSpecificOutput JSON (empty body = no decision). Closing the
///     connection (the host killed the hook) withdraws the request.
extension AgentServer {
    /// Handle the hook endpoints; false for any other path.
    func handleHookRequest(_ request: LocalHTTP.Request, connection: NWConnection) -> Bool {
        switch request.path {
        case "/activity":
            handleActivity(request, connection: connection)
        case "/permission":
            handlePermission(request, connection: connection)
        default:
            return false
        }
        return true
    }

    private func handleActivity(_ request: LocalHTTP.Request, connection: NWConnection) {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let report = HookReport(json: json),
              let surfaceID = request.headers["x-pigeon-surface"], !surfaceID.isEmpty
        else {
            respond(connection, status: 400)
            return
        }
        // The process that ran the hook (the reporter script, or pi
        // itself); older reporters don't send it.
        let reporter = request.headers["x-pigeon-reporter"].flatMap { pid_t($0) }.flatMap { $0 > 1 ? $0 : nil }
        Task { @MainActor in
            let accepted = TabActivityMonitor.shared.handle(report, surfaceID: surfaceID, reporter: reporter)
            self.respond(connection, status: accepted ? 200 : 404)
        }
    }

    private func handlePermission(_ request: LocalHTTP.Request, connection: NWConnection) {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let surfaceID = request.headers["x-pigeon-surface"], !surfaceID.isEmpty
        else {
            respond(connection, status: 400)
            return
        }
        Task { @MainActor in
            guard RemoteControl.shared.isEnabled,
                  TabManager.tab(agentSurfaceID: surfaceID) != nil
            else {
                self.respond(connection, decision: .release)
                return
            }
            let pending = PermissionBroker.makeRequest(json: json, surfaceID: surfaceID)
            self.withdrawOnDisconnect(connection, requestID: pending.id)
            let decision = await PermissionBroker.shared.hold(pending)
            self.respond(connection, decision: decision, for: pending)
        }
    }

    /// The request body is fully read; the next thing the hook's curl does
    /// is close the socket — which only happens early if the host killed
    /// the hook (local answer, Esc). That withdraws the request.
    private func withdrawOnDisconnect(_ connection: NWConnection, requestID: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
            _, _, isComplete, error in
            guard isComplete || error != nil else { return }
            Task { @MainActor in
                PermissionBroker.shared.resolve(id: requestID, decision: .release, by: .agent)
            }
        }
    }

    private func respond(
        _ connection: NWConnection, decision: PermissionBroker.Decision,
        for request: PermissionBroker.Request? = nil
    ) {
        // No decision = an empty body, which the hosts read as "ask the
        // user yourself".
        let response = request.flatMap { Self.hookOutput(for: decision, request: $0) }
            .map { LocalHTTP.Response(json: $0) }
            ?? LocalHTTP.Response(status: 200, contentType: "application/json")
        LocalHTTP.send(response, on: connection)
    }

    /// The PermissionRequest hook output both hosts understand. Questions
    /// and plans (Claude Code only) are answered with "allow" plus an
    /// updatedInput carrying the answer — a bare "allow" is ignored for
    /// them and Claude Code shows its own dialog.
    static func hookOutput(
        for decision: PermissionBroker.Decision, request: PermissionBroker.Request
    ) -> [String: Any]? {
        let verdict: [String: Any]
        switch (decision, request.kind) {
        case (.release, _):
            return nil
        case (.answer(let answers), .questions(let form)):
            verdict = ["behavior": "allow", "updatedInput": form.updatedInput(answers: answers)]
        case (.answer, _), (.allow, .questions):
            // resolve() refuses these; never send something that would
            // look like an answer without being one.
            return nil
        case (.allow, .plan(let plan)):
            verdict = ["behavior": "allow", "updatedInput": plan.inputObject]
        case (.allow, .tool):
            verdict = ["behavior": "allow"]
        case (.deny(let reason), .plan):
            verdict = [
                "behavior": "deny",
                "message": reason.map { "The user did not approve the plan: \($0)" }
                    ?? "The user did not approve the plan. Stay in plan mode and ask what to change.",
            ]
        case (.deny(let reason), .questions):
            verdict = [
                "behavior": "deny",
                "message": reason.map { "The user declined to answer: \($0)" }
                    ?? "The user declined to answer these questions. Ask how to proceed instead.",
            ]
        case (.deny(let reason), .tool):
            verdict = [
                "behavior": "deny",
                "message": reason.map { "Denied by the user: \($0)" }
                    ?? "Denied by the user. Do not retry this action; ask how to proceed instead.",
            ]
        }
        return ["hookSpecificOutput": [
            "hookEventName": "PermissionRequest",
            "decision": verdict,
        ]]
    }
}
