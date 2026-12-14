import Foundation

/// Integrations that let coding agents (pi, Claude Code, Codex) report
/// their real run state to Pigeon. The sidebar spinner follows these
/// events exclusively; terminal input and output are never interpreted
/// as agent state.
///
/// Two moving parts:
///
/// - One shared reporter script, `~/.config/pigeon/hooks/pigeon-activity`.
///   It is env-driven: PIGEON_AGENT_PORT / PIGEON_AGENT_TOKEN /
///   PIGEON_SURFACE_ID are inherited from the environment of whatever
///   process fired the hook (the tab's shell → the agent), so a single
///   file serves dev and production Pigeon alike and always reports to
///   the right instance and tab. Outside Pigeon it no-ops silently.
///
/// - Per-agent hook configuration pointing at that script. JSON configs
///   are merged in place — unknown keys and the user's own hooks are
///   preserved; our entries are exactly the ones whose command mentions
///   the reporter name, which is also how removal finds them.
///
/// Events: `busy` lights the spinner, `idle` clears it (and flags
/// unread; carries the agent's final reply when the host provides one),
/// `ping` establishes an idle baseline at session start, `attention`
/// says the agent is waiting on the user, and `permission` hands a tool
/// approval to Pigeon (PermissionBroker) and blocks for its decision.
enum ActivityHooks {
    enum Source: String, CaseIterable {
        case pi
        case claudeCode = "claude-code"
        case codex

        var displayName: String {
            switch self {
            case .pi: return "pi"
            case .claudeCode: return "Claude Code"
            case .codex: return "Codex"
            }
        }
    }

    enum HookError: LocalizedError {
        /// The user (or their tooling) explicitly opted out of Codex
        /// hooks; we won't silently flip their choice back.
        case codexFeatureDisabled

        var errorDescription: String? {
            switch self {
            case .codexFeatureDisabled:
                return "Codex hooks are disabled in ~/.codex/config.toml "
                    + "(features.hooks = false). Enable them to use this."
            }
        }
    }

    static let reporterName = "pigeon-activity"
    /// Keep JSON hook commands byte-for-byte stable while upgrading the
    /// shared reporter. Codex trusts the command itself, so needlessly
    /// changing this marker would invalidate an already-approved hook.
    private static let jsonHookVersionMarker = "pigeon-activity-v2"

    /// Where every file lives, relative to one home directory. The app
    /// always uses the real home (`.user`); tests point it at a scratch
    /// directory so they never touch the user's agent configs.
    struct Location {
        let home: URL

        static var user: Location {
            Location(home: FileManager.default.homeDirectoryForCurrentUser)
        }

        /// The reporter is stateless glue driven by per-tab env vars, so it
        /// lives in the production config directory regardless of which
        /// app variant installed it — both variants share it happily.
        var reporter: URL {
            home.appendingPathComponent(".config/pigeon/hooks/\(reporterName)")
        }
        var claudeSettings: URL { home.appendingPathComponent(".claude/settings.json") }
        var codexHooks: URL { home.appendingPathComponent(".codex/hooks.json") }
        var codexConfig: URL { home.appendingPathComponent(".codex/config.toml") }
        var piExtension: URL {
            home.appendingPathComponent(".pi/agent/extensions/\(reporterName).ts")
        }

        func hookConfig(for source: Source) -> URL? {
            switch source {
            case .pi: return nil
            case .claudeCode: return claudeSettings
            case .codex: return codexHooks
            }
        }
    }

    // MARK: - Reporter script

    static func isReporterInstalled(at location: Location = .user) -> Bool {
        let url = location.reporter
        guard FileManager.default.isExecutableFile(atPath: url.path),
              let installed = try? String(contentsOf: url, encoding: .utf8)
        else { return false }
        return installed.contains(reporterVersionMarker)
    }

    private static func installReporter(at location: Location) throws {
        let url = location.reporter
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        try Data(reporterScript.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }

    // MARK: - Per-source status

    /// One entry in a JSON hook config (Claude Code settings.json, Codex
    /// hooks.json).
    private struct JSONHook {
        let event: String
        let action: String
        /// Save stdin to a file and pass its path. Kept for the prompt
        /// hooks so their commands stay byte-identical to what earlier
        /// versions installed (Codex re-asks for trust when a command
        /// changes); the v4 reporter reads stdin itself for every other
        /// event.
        var promptFile = false
        /// Seconds the host waits for the command. nil = host default.
        var timeout: Int?
    }

    /// The permission hook holds until someone decides in Pigeon; the
    /// reporter's own request gives up just before this.
    private static let permissionHookTimeout = 3600

    private static func jsonHooks(for source: Source) -> [JSONHook] {
        var hooks = [
            JSONHook(event: "SessionStart", action: "ping"),
            JSONHook(event: "UserPromptSubmit", action: "busy", promptFile: true),
            JSONHook(event: "Stop", action: "idle"),
            JSONHook(event: "StopFailure", action: "idle"),
            // idle, not a new event: older Pigeon builds share these hooks
            // and only know busy/idle/ping. The SessionEnd hook name in the
            // forwarded input tells current Pigeon the session is over.
            JSONHook(event: "SessionEnd", action: "idle"),
            JSONHook(
                event: "PermissionRequest", action: "permission",
                timeout: permissionHookTimeout),
        ]
        switch source {
        case .claudeCode:
            hooks.append(JSONHook(event: "Notification", action: "attention"))
            // A background subagent that ends without the turn that takes
            // its report (killed): the spinner can't wait for that turn.
            // A new action, not idle: older Pigeon builds share these hooks
            // and would take it for the end of the main turn.
            hooks.append(JSONHook(event: "SubagentStop", action: "subagent"))
        case .codex:
            // Esc interrupts a Codex turn without a Stop event. Codex caps
            // Interrupt hooks at 3 s (default 1 s).
            hooks.append(JSONHook(event: "Interrupt", action: "idle", timeout: 3))
        case .pi:
            return []
        }
        return hooks
    }

    static func isInstalled(_ source: Source, at location: Location = .user) -> Bool {
        guard isReporterInstalled(at: location) else { return false }
        guard let url = location.hookConfig(for: source) else {
            guard let installed = try? String(contentsOf: location.piExtension, encoding: .utf8)
            else { return false }
            return installed.contains(reporterVersionMarker)
        }
        return jsonHookEventsAreCurrent(at: url, events: jsonHooks(for: source).map(\.event))
    }

    /// Bring integrations installed by an older Pigeon up to the current
    /// protocol. Presence is checked independently of version so an app
    /// update repairs stale scripts and commands without requiring a
    /// remove/reinstall cycle in Settings.
    static func upgradeInstalledHooks(at location: Location = .user) {
        for source in Source.allCases
        where isConfigured(source, at: location) && !isInstalled(source, at: location) {
            do {
                try install(source, at: location)
            } catch {
                Ghostty.logger.error(
                    "activity hooks: failed to upgrade \(source.rawValue): \(error.localizedDescription)")
            }
        }
    }

    private static func isConfigured(_ source: Source, at location: Location) -> Bool {
        guard let url = location.hookConfig(for: source) else {
            return FileManager.default.fileExists(atPath: location.piExtension.path)
        }
        return jsonHooksMentionReporter(at: url)
    }

    // MARK: - Install / remove

    static func install(_ source: Source, at location: Location = .user) throws {
        // Validate the host's config before touching anything, so a file
        // Pigeon refuses to rewrite leaves no half-installed state behind.
        let merged: [String: Any]?
        if let url = location.hookConfig(for: source) {
            merged = try mergedJSONHooks(at: url, source: source)
        } else {
            merged = nil
        }
        if source == .codex {
            try ensureCodexHooksEnabled(at: location.codexConfig)
        }
        try installReporter(at: location)
        if let url = location.hookConfig(for: source) {
            if let merged { try HookConfigFiles.writeJSONObject(merged, to: url) }
        } else {
            try installPiExtension(at: location)
        }
    }

    static func remove(_ source: Source, at location: Location = .user) throws {
        if let url = location.hookConfig(for: source) {
            try removeJSONHooks(at: url, events: jsonHooks(for: source).map(\.event))
        } else {
            try removeIfPresent(location.piExtension)
        }
        // The reporter only matters while some agent still points at it.
        if !Source.allCases.contains(where: { isConfigured($0, at: location) }) {
            try removeIfPresent(location.reporter)
        }
    }

    // MARK: - JSON hook merge (Claude Code settings.json, Codex hooks.json)

    /// Both hosts use the same shape: `hooks.<Event>[].hooks[].command`.
    /// Ours are appended per event; entries mentioning the reporter name
    /// (ours or stale copies from another variant) are replaced; anything
    /// else in the file is preserved. A file whose shape isn't that (or
    /// isn't JSON at all) throws instead of being replaced. nil = the file
    /// already says exactly this; leave its formatting alone.
    private static func mergedJSONHooks(at url: URL, source: Source) throws -> [String: Any]? {
        let original = try HookConfigFiles.readJSONObject(at: url)
        var root = original ?? [:]
        var hooks: [String: Any]
        switch root["hooks"] {
        case nil: hooks = [:]
        case let existing as [String: Any]: hooks = existing
        default: throw HookConfigFiles.Failure.unexpectedShape(url, "\"hooks\" isn't an object")
        }

        for hook in jsonHooks(for: source) {
            var groups: [Any]
            switch hooks[hook.event] {
            case nil: groups = []
            case let existing as [Any]: groups = existing
            default:
                throw HookConfigFiles.Failure.unexpectedShape(
                    url, "hooks.\(hook.event) isn't a list")
            }
            groups.removeAll(where: isOurGroup)
            var command =
                "$HOME/.config/pigeon/hooks/\(reporterName) \(hook.action) \(source.rawValue)"
            if hook.promptFile {
                // Both hosts deliver event JSON on stdin. Preserve it in a
                // temporary file so prompt text is never interpolated into
                // shell or JSON syntax.
                command = "f=$(mktemp); cat > \"$f\"; \(command) \"$f\"; rm -f \"$f\""
            }
            command += " # \(jsonHookVersionMarker)"
            var entry: [String: Any] = [
                "type": "command",
                // Both hosts run command hooks through a shell, so $HOME
                // expands; the path must not depend on which app variant
                // did the installing.
                "command": command,
            ]
            if let timeout = hook.timeout { entry["timeout"] = timeout }
            groups.append(["hooks": [entry]])
            hooks[hook.event] = groups
        }

        root["hooks"] = hooks
        if let original, NSDictionary(dictionary: original).isEqual(to: root) { return nil }
        return root
    }

    /// Removes our groups and nothing else. A missing file, or one with no
    /// hooks object, has nothing of ours in it; an unparsable one throws
    /// rather than being rewritten.
    private static func removeJSONHooks(at url: URL, events: [String]) throws {
        guard let original = try HookConfigFiles.readJSONObject(at: url),
              var hooks = original["hooks"] as? [String: Any]
        else { return }
        var root = original
        for event in events {
            guard var groups = hooks[event] as? [Any] else { continue }
            groups.removeAll(where: isOurGroup)
            if groups.isEmpty { hooks.removeValue(forKey: event) }
            else { hooks[event] = groups }
        }
        if hooks.isEmpty { root.removeValue(forKey: "hooks") }
        else { root["hooks"] = hooks }
        if NSDictionary(dictionary: original).isEqual(to: root) { return }
        try HookConfigFiles.writeJSONObject(root, to: url)
    }

    private static func jsonHookGroups(at url: URL) -> [String: [Any]] {
        guard let root = try? HookConfigFiles.readJSONObject(at: url),
              let hooks = root["hooks"] as? [String: Any]
        else { return [:] }
        return hooks.compactMapValues { $0 as? [Any] }
    }

    /// Every event has one of our groups, carrying the current command
    /// marker.
    private static func jsonHookEventsAreCurrent(at url: URL, events: [String]) -> Bool {
        let groups = jsonHookGroups(at: url)
        return events.allSatisfy { event in
            groups[event]?.contains { group in
                commands(in: group).contains {
                    $0.contains(reporterName) && $0.contains(jsonHookVersionMarker)
                }
            } == true
        }
    }

    private static func jsonHooksMentionReporter(at url: URL) -> Bool {
        jsonHookGroups(at: url).values.contains { $0.contains(where: isOurGroup) }
    }

    /// A matcher group is ours if any of its hook commands invokes the
    /// reporter script (matched by name, not full path, so entries from
    /// either config directory count).
    private static func isOurGroup(_ group: Any) -> Bool {
        commands(in: group).contains { $0.contains(reporterName) }
    }

    private static func commands(in group: Any) -> [String] {
        guard let group = group as? [String: Any],
              let hooks = group["hooks"] as? [Any]
        else { return [] }
        return hooks.compactMap { ($0 as? [String: Any])?["command"] as? String }
    }

    // MARK: - Codex feature flag (config.toml)

    /// Codex gates hooks behind `features.hooks`. Enabled by default in
    /// recent versions; if the key is absent we add it under `[features]`,
    /// and if the user explicitly set it to false we refuse rather than
    /// override their choice.
    private static func ensureCodexHooksEnabled(at url: URL) throws {
        let existing: String
        if let data = try HookConfigFiles.readIfPresent(url) {
            guard let text = String(data: data, encoding: .utf8) else {
                throw HookConfigFiles.Failure.unreadable(url, "isn't UTF-8 text")
            }
            existing = text
        } else {
            existing = ""
        }
        guard let updated = try HookConfigFiles.enablingCodexHooks(in: existing, file: url)
        else { return }
        try UserFiles.write(Data(updated.utf8), to: url)
    }

    // MARK: - pi extension

    private static func installPiExtension(at location: Location) throws {
        let url = location.piExtension
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        try UserFiles.write(Data(piExtensionSource.utf8), to: url)
    }
}
