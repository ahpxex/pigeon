import Foundation

/// The hook installer edits files the user owns (Claude Code settings,
/// Codex hooks and config). Everything here runs against a scratch home.
func activityHooksTests(_ t: Harness) {
    typealias Hooks = ActivityHooks

    func commands(_ root: [String: Any]?, _ event: String) -> [String] {
        ((root?["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? [])
            .flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
    }

    // Codex trusts a hook by its exact command string, so these must never
    // change (they are what every earlier Pigeon installed).
    t.test("hook commands stay byte-identical") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try Hooks.install(.claudeCode, at: at)
        try Hooks.install(.codex, at: at)
        let claude = home.json(".claude/settings.json")
        let codex = home.json(".codex/hooks.json")
        t.equal(commands(claude, "UserPromptSubmit"), [
            #"f=$(mktemp); cat > "$f"; $HOME/.config/pigeon/hooks/pigeon-activity busy claude-code "$f"; rm -f "$f" # pigeon-activity-v2"#,
        ])
        t.equal(commands(claude, "Stop"), [
            "$HOME/.config/pigeon/hooks/pigeon-activity idle claude-code # pigeon-activity-v2",
        ])
        t.equal(commands(claude, "Notification"), [
            "$HOME/.config/pigeon/hooks/pigeon-activity attention claude-code # pigeon-activity-v2",
        ])
        t.equal(commands(claude, "SubagentStop"), [
            "$HOME/.config/pigeon/hooks/pigeon-activity subagent claude-code # pigeon-activity-v2",
        ])
        t.equal(commands(codex, "SubagentStop"), [], "Codex has no background subagents")
        t.equal(commands(codex, "PermissionRequest"), [
            "$HOME/.config/pigeon/hooks/pigeon-activity permission codex # pigeon-activity-v2",
        ])
        t.equal(commands(codex, "Interrupt"), [
            "$HOME/.config/pigeon/hooks/pigeon-activity idle codex # pigeon-activity-v2",
        ])
        let permission = ((codex?["hooks"] as? [String: Any])?["PermissionRequest"]
            as? [[String: Any]])?.first?["hooks"] as? [[String: Any]]
        t.equal(permission?.first?["timeout"] as? Int, 3600, "permission timeout")
        t.check(Hooks.isInstalled(.claudeCode, at: at), "claude installed")
        t.check(Hooks.isInstalled(.codex, at: at), "codex installed")
        t.check(Hooks.isReporterInstalled(at: at), "reporter installed")
    }

    t.test("merge keeps the user's settings and hooks, writes no escaped slashes") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try home.write(".claude/settings.json", """
            {
              "model": "opus",
              "env": {"PATH_HINT": "/opt/tools/bin"},
              "hooks": {
                "Stop": [{"hooks": [{"type": "command", "command": "say done"}]}],
                "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/local/bin/guard"}]}]
              }
            }
            """)
        try Hooks.install(.claudeCode, at: at)
        let root = home.json(".claude/settings.json")
        t.equal(root?["model"] as? String, "opus", "model")
        t.equal((root?["env"] as? [String: Any])?["PATH_HINT"] as? String, "/opt/tools/bin", "env")
        t.equal(commands(root, "PreToolUse"), ["/usr/local/bin/guard"])
        let stop = commands(root, "Stop")
        t.equal(stop.count, 2, "Stop groups")
        t.equal(stop.first, "say done", "user's Stop hook first")
        t.check(home.read(".claude/settings.json")?.contains(#"\/"#) == false, "no \\/ escapes")
    }

    t.test("reinstall is idempotent and replaces stale entries") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try home.write(".codex/hooks.json", """
            {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "$HOME/.config/pigeon-dev/hooks/pigeon-activity idle codex"}]}]}}
            """)
        try Hooks.install(.codex, at: at)
        let first = home.read(".codex/hooks.json")
        try Hooks.install(.codex, at: at)
        t.equal(home.read(".codex/hooks.json"), first, "second install output")
        t.equal(commands(home.json(".codex/hooks.json"), "Stop"), [
            "$HOME/.config/pigeon/hooks/pigeon-activity idle codex # pigeon-activity-v2",
        ])
    }

    t.test("an already-current file keeps its formatting") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try Hooks.install(.claudeCode, at: at)
        // Re-save in the host's own style (2-space indent, insertion order).
        let root = home.json(".claude/settings.json") ?? [:]
        var restyled = try JSONSerialization.data(withJSONObject: ["zzz": 1].merging(root) { a, _ in a },
                                                  options: [.withoutEscapingSlashes])
        restyled.append(contentsOf: Array("\n".utf8))
        try restyled.write(to: home.path(".claude/settings.json"))
        let before = home.read(".claude/settings.json")
        try Hooks.install(.claudeCode, at: at)
        t.equal(home.read(".claude/settings.json"), before, "bytes after reinstall")
        try Hooks.remove(.codex, at: at)  // nothing of codex's in there
        t.equal(home.read(".claude/settings.json"), before, "bytes after unrelated remove")
    }

    t.test("an unparsable settings file is never rewritten") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        let jsonc = """
            {
              // comments are not JSON
              "model": "opus",
            }
            """
        try home.write(".claude/settings.json", jsonc)
        let error = t.throwsError("install over JSONC") { try Hooks.install(.claudeCode, at: at) }
        t.check(error?.localizedDescription.contains("isn't valid JSON") == true,
                "error explains: \(error?.localizedDescription ?? "nil")")
        t.equal(home.read(".claude/settings.json"), jsonc, "file content")
        t.check(!Hooks.isReporterInstalled(at: at), "nothing half-installed")
        _ = t.throwsError("remove over JSONC") { try Hooks.remove(.claudeCode, at: at) }
        t.equal(home.read(".claude/settings.json"), jsonc, "file content after remove")
    }

    t.test("unexpected JSON shapes are refused, not replaced") {
        for (body, reason) in [
            ("[1, 2]", "top level"),
            (#"{"hooks": "none"}"#, "\"hooks\" isn't an object"),
            (#"{"hooks": {"Stop": {"hooks": []}}}"#, "hooks.Stop isn't a list"),
        ] {
            let home = try ScratchHome()
            try home.write(".codex/hooks.json", body)
            let error = t.throwsError(body) {
                try Hooks.install(.codex, at: Hooks.Location(home: home.url))
            }
            t.check(error?.localizedDescription.contains(reason) == true,
                    "\(body): \(error?.localizedDescription ?? "nil")")
            t.equal(home.read(".codex/hooks.json"), body, "file content")
            t.equal(home.read(".codex/config.toml"), nil, "config.toml untouched")
        }
    }

    t.test("an empty settings file is treated as empty") {
        let home = try ScratchHome()
        try home.write(".claude/settings.json", "\n")
        try Hooks.install(.claudeCode, at: Hooks.Location(home: home.url))
        t.equal(commands(home.json(".claude/settings.json"), "Stop").count, 1, "Stop groups")
    }

    t.test("symlinked settings are written through, permissions kept") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try home.write("dotfiles/claude/settings.json", #"{"model": "opus"}"#, mode: 0o600)
        try FileManager.default.createDirectory(
            at: home.path(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: home.path(".claude/settings.json").path,
            withDestinationPath: "../dotfiles/claude/settings.json")
        try Hooks.install(.claudeCode, at: at)
        t.check(home.isSymlink(".claude/settings.json"), "link survives install")
        t.equal(commands(home.json("dotfiles/claude/settings.json"), "Stop").count, 1, "target updated")
        t.equal(home.mode("dotfiles/claude/settings.json"), 0o600, "mode")
        try Hooks.remove(.claudeCode, at: at)
        t.check(home.isSymlink(".claude/settings.json"), "link survives remove")
        t.equal(home.json("dotfiles/claude/settings.json")?["hooks"] == nil, true, "hooks removed")
        t.equal(home.mode("dotfiles/claude/settings.json"), 0o600, "mode after remove")
    }

    t.test("remove takes only ours and drops the reporter last") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try home.write(".claude/settings.json", """
            {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}
            """)
        try Hooks.install(.claudeCode, at: at)
        try Hooks.install(.pi, at: at)
        try Hooks.remove(.claudeCode, at: at)
        let root = home.json(".claude/settings.json")
        t.equal(commands(root, "Stop"), ["say done"])
        t.equal((root?["hooks"] as? [String: Any])?.keys.sorted(), ["Stop"], "remaining events")
        t.check(Hooks.isReporterInstalled(at: at), "reporter kept while pi uses it")
        try Hooks.remove(.pi, at: at)
        t.check(!FileManager.default.fileExists(atPath: at.reporter.path), "reporter removed")
        try Hooks.remove(.pi, at: at)  // already gone: not an error
    }

    t.test("upgrade rewrites stale installs only") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try home.write(".claude/settings.json", """
            {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "$HOME/.config/pigeon/hooks/pigeon-activity idle claude-code"}]}]}}
            """)
        Hooks.upgradeInstalledHooks(at: at)
        t.check(Hooks.isInstalled(.claudeCode, at: at), "claude upgraded")
        t.check(!FileManager.default.fileExists(atPath: at.codexHooks.path), "codex untouched")
        t.check(!FileManager.default.fileExists(atPath: at.piExtension.path), "pi untouched")
    }

    // Older Pigeon builds share these files and rewrite any copy that
    // lacks their own marker, so every earlier marker must stay, spelled
    // out in full (they check by substring).
    t.test("installed files keep every earlier version's marker") {
        let current = Int(Hooks.reporterVersionMarker.split(separator: "v").last ?? "") ?? 0
        t.check(current >= 7, "marker parses")
        for (name, text) in [("reporter", Hooks.reporterScript), ("pi extension", Hooks.piExtensionSource)] {
            for version in 3...current {
                t.check(text.contains("pigeon-activity-v\(version)"), "\(name) keeps pigeon-activity-v\(version)")
            }
        }
    }

    t.test("pi extension reports its session and file") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try Hooks.install(.pi, at: at)
        let installed = try String(contentsOf: at.piExtension, encoding: .utf8)
        t.check(installed.contains("getSessionId") && installed.contains("getSessionFile"), "session fields")
        t.check(installed.contains(#"report("transcript", ctx)"#), "file reported once it exists")
        t.check(Hooks.isInstalled(.pi, at: at), "current")
    }

    t.test("codex install enables the feature flag and respects false") {
        let home = try ScratchHome()
        let at = Hooks.Location(home: home.url)
        try home.write(".codex/config.toml", "model = \"o3\"\n", mode: 0o600)
        try Hooks.install(.codex, at: at)
        t.equal(home.read(".codex/config.toml"),
                "model = \"o3\"\n\n[features]\nhooks = true # added by Pigeon\n", "config.toml")
        t.equal(home.mode(".codex/config.toml"), 0o600, "mode")
        try Hooks.install(.codex, at: at)
        t.equal(home.read(".codex/config.toml"),
                "model = \"o3\"\n\n[features]\nhooks = true # added by Pigeon\n", "unchanged on reinstall")

        let off = try ScratchHome()
        try off.write(".codex/config.toml", "[features]\nhooks = false\n")
        let error = t.throwsError("hooks = false") {
            try Hooks.install(.codex, at: Hooks.Location(home: off.url))
        }
        t.check(error is ActivityHooks.HookError, "codexFeatureDisabled: \(String(describing: error))")
        t.equal(off.read(".codex/hooks.json"), nil, "no hooks written")
    }
}

func codexFeatureFlagTests(_ t: Harness) {
    let file = URL(fileURLWithPath: "/tmp/config.toml")
    func edit(_ text: String) throws -> String? {
        try HookConfigFiles.enablingCodexHooks(in: text, file: file)
    }
    func disabled(_ text: String, line: Int = #line) {
        let error = t.throwsError("disabled", line: line) { _ = try edit(text) }
        t.check(error is ActivityHooks.HookError, "expected codexFeatureDisabled, got \(String(describing: error)) (line \(line))")
    }

    t.test("toml: already enabled in its many spellings") {
        for text in [
            "[features] # added by Pigeon\nhooks = true\n",  // what older Pigeon wrote
            "[features]\nhooks = true\n",
            "  [ features ]  # c\n  hooks=true # c\n",
            "[\"features\"]\n\"hooks\" = true\n",
            "features.hooks = true\n",
            "features = { other = 1, hooks = true }\n",
            "[features]\nhooks = \"yes\"\n",  // malformed: Codex reports it
            "[features]\r\nhooks = true\r\n",
        ] {
            t.equal(try edit(text), nil, text.debugDescription)
        }
    }

    t.test("toml: explicitly disabled is refused") {
        disabled("[features]\nhooks = false\n")
        disabled("features.hooks = false\n")
        disabled("features = { hooks = false }\n")
        disabled("[features]\r\nhooks = false\r\n")
    }

    t.test("toml: inserted under an existing [features] header") {
        t.equal(try edit("a = 1\n[features] # mine\nother = true\n[tui]\nx = 1\n"),
                "a = 1\n[features] # mine\nhooks = true # added by Pigeon\nother = true\n[tui]\nx = 1\n")
        t.equal(try edit("[features]\r\nother = true\r\n"),
                "[features]\r\nhooks = true # added by Pigeon\r\nother = true\r\n", "CRLF")
        t.equal(try edit("[features]"), "[features]\nhooks = true # added by Pigeon", "no final newline")
    }

    t.test("toml: root dotted features keys get a dotted hooks key") {
        t.equal(try edit("features.other = true\nmodel = \"x\"\n"),
                "features.other = true\nfeatures.hooks = true # added by Pigeon\nmodel = \"x\"\n")
    }

    t.test("toml: inline features table without hooks is refused") {
        let error = t.throwsError("inline") { _ = try edit("features = { other = 1 }\n") }
        t.check(error?.localizedDescription.contains("inline table") == true,
                String(describing: error))
    }

    t.test("toml: appended when absent, without doubling newlines") {
        t.equal(try edit(""), "[features]\nhooks = true # added by Pigeon\n")
        t.equal(try edit("a = 1\n"), "a = 1\n\n[features]\nhooks = true # added by Pigeon\n")
        t.equal(try edit("a = 1"), "a = 1\n\n[features]\nhooks = true # added by Pigeon\n")
        t.equal(try edit("a = 1\r\n"), "a = 1\r\n\r\n[features]\r\nhooks = true # added by Pigeon\r\n")
    }

    t.test("toml: look-alikes are not the flag") {
        let cases = [
            "[features]\nhooks_extra = false\n",
            "[features.sub]\nhooks = false\n",
            "[profiles.features]\nhooks = false\n",
            "[[features]]\nhooks = false\n",
            "prompt = \"\"\"\n[features]\nhooks = false\n\"\"\"\n",
            "prompt = '''\n[features]\nhooks = false\n'''\n",
            "list = [\n  [1, 2],\n]\nhooks = false\n",
            "s = \"# not a comment [features]\"\nhooks = false\n",
            "# [features]\n# hooks = false\n",
        ]
        for text in cases {
            do {
                let result = try edit(text)
                t.check(result?.contains("hooks = true # added by Pigeon\n") == true,
                        "\(text.debugDescription) → \(String(describing: result))")
            } catch {
                t.check(false, "\(text.debugDescription) threw \(error)")
            }
        }
    }

    t.test("toml: multi-line array before the real header doesn't confuse the table") {
        disabled("x = [\n  \"[features]\",\n  [1],\n]\n[features]\nhooks = false\n")
        disabled("s = \"\"\"\nquoted \"\"\" [x]\n[features]\nhooks = false\n")
    }
}
