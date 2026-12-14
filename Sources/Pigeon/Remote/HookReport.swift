import Foundation

/// One coding-agent hook event as delivered to `POST /activity`: the
/// host's own hook input (Claude Code / Codex JSON, forwarded verbatim by
/// the reporter script) or pi's extension payload, plus the event and
/// source Pigeon's hook command named.
struct HookReport {
    /// busy | idle | ping | attention | subagent | transcript (pi: the
    /// session file it named earlier now exists — its folder didn't)
    let event: String
    /// pi | claude-code | codex
    let source: String?
    /// The user's message (busy). Nil for a turn the agent started itself.
    let prompt: String?
    /// busy: the agent started this turn on its own, not on a message from
    /// the user. Claude Code fires UserPromptSubmit for a turn it starts on
    /// a background task's notification, with its <task-notification>
    /// envelope as the "prompt" (the transcript marks that entry with
    /// `origin.kind == "task-notification"`), and for the turn that takes
    /// a background subagent's final report (<agent-message from="…">).
    let selfStarted: Bool
    /// The agent's final message of the turn (idle).
    let reply: String?
    /// What the agent is waiting for (attention).
    let message: String?
    /// attention: the wait is over (pi's ui_prompt_end).
    let attentionCleared: Bool
    /// attention: Claude Code's notification type, when present.
    let notificationType: String?
    /// The agent process is going away (SessionEnd / pi shutdown).
    let ended: Bool
    /// The host's conversation id (Claude Code, Codex). A SessionStart
    /// carrying the id of the conversation already running is that same
    /// conversation continuing — Claude Code fires one after compacting,
    /// possibly mid-turn. (The host's own `source` field, which says
    /// "compact", is shadowed by the source the reporter splices in.)
    let sessionID: String?
    /// The host's name for the hook that fired (Claude Code, Codex:
    /// `hook_event_name`), for the activity log.
    let hostEvent: String?
    /// idle (Claude Code's Stop): the background subagents still running
    /// as the turn ends — Claude Code lists its background tasks with the
    /// Stop. nil when the host doesn't say. Background shell commands
    /// (a dev server) aren't counted: they run until someone stops them.
    let runningSubagents: [String]?
    /// subagent (SubagentStop): the subagent that finished.
    let agentID: String?
    /// Where the host keeps the conversation's transcript (Claude Code,
    /// Codex, pi's extension: `transcript_path`). As reported — anyone could send it;
    /// AgentSessions decides whether it may be read.
    let transcriptPath: String?

    static let events: Set<String> = ["busy", "idle", "ping", "attention", "subagent", "transcript"]
    private static let selfStartedEnvelopes = ["<task-notification>", "<agent-message "]

    init?(json: [String: Any]) {
        // The reporter splices pigeon_* keys in last; they are the
        // unambiguous copies (a host payload may carry its own `source`).
        guard let event = (json["pigeon_event"] as? String) ?? (json["event"] as? String),
              Self.events.contains(event)
        else { return nil }
        self.event = event
        source = (json["pigeon_source"] as? String) ?? (json["source"] as? String)
        let prompt = Self.text(json["prompt"])
        selfStarted = prompt.map { prompt in
            Self.selfStartedEnvelopes.contains { prompt.hasPrefix($0) }
        } ?? false
        self.prompt = selfStarted ? nil : prompt
        reply = Self.text(json["last_assistant_message"]) ?? Self.text(json["reply"])
        message = Self.text(json["message"])
        attentionCleared = json["cleared"] as? Bool == true
        notificationType = json["notification_type"] as? String
        ended = json["hook_event_name"] as? String == "SessionEnd"
            || json["ended"] as? Bool == true
        sessionID = Self.text(json["session_id"])
        hostEvent = json["hook_event_name"] as? String
        runningSubagents = (json["background_tasks"] as? [Any]).map { tasks in
            tasks.compactMap { task in
                guard let task = task as? [String: Any],
                      task["type"] as? String == "subagent",
                      task["status"] as? String == "running"
                else { return nil }
                return Self.text(task["id"])
            }
        }
        agentID = Self.text(json["agent_id"])
        transcriptPath = Self.text(json["transcript_path"])
    }

    /// Convenience for callers that only have the core fields (driver).
    init(event: String, source: String?, prompt: String? = nil, reply: String? = nil) {
        self.event = event
        self.source = source
        self.prompt = prompt
        self.reply = reply
        selfStarted = false
        message = nil
        attentionCleared = false
        notificationType = nil
        ended = false
        sessionID = nil
        hostEvent = nil
        runningSubagents = nil
        agentID = nil
        transcriptPath = nil
    }

    /// Claude Code notifications that do not mean "blocked on the user".
    /// permission_prompt is covered by the PermissionRequest hook (Pigeon
    /// holds the request itself), idle_prompt just means "done a while
    /// ago", the rest are informational.
    private static let passiveNotifications: Set<String> = [
        "permission_prompt", "idle_prompt", "auth_success", "elicitation_complete",
        "elicitation_response", "agent_completed", "quota_auto_resume_fired",
        "quota_auto_resume_stale", "quota_auto_resume_disabled", "plugin_notification",
    ]

    /// An attention report that actually means the agent is blocked on
    /// the user.
    var isBlockingAttention: Bool {
        guard event == "attention", !attentionCleared else { return false }
        if let notificationType, Self.passiveNotifications.contains(notificationType) {
            return false
        }
        return true
    }

    private static func text(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
