import Foundation

/// Mutating counterpart of RunReadOnlyCommand. Same injection-free shape —
/// argv arrays, allowlisted bare binaries, direct exec, never a shell.
/// Reversible calls (mv, cp, mkdir, chmod, git add/commit/fetch/pull/
/// clone…) run freely; the ones `MutationRisk` names — irrecoverable,
/// outward-facing, or planting something that runs later — stop for
/// user confirmation, with a natural-language `intent` as the prompt.
struct RunMutatingCommand: AgentTool {
    /// Binaries that mutate the filesystem or repository state. The
    /// allowlist keeps the surface intentional: no interpreters, no
    /// installs; the only network traffic is git's remotes.
    static let allowedBinaries: [String] = [
        "mv", "cp", "mkdir", "rmdir", "touch", "ln", "rm", "chmod", "git",
    ]

    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "run_mutating_command",
            description: """
            Run a command that CHANGES files or repository state (move, \
            copy, delete, mkdir, chmod, git — including fetch, pull, \
            clone, push). Pass argv as arrays (no shell). \
            Allowed binaries: \
            \(Self.allowedBinaries.sorted().joined(separator: ", ")). \
            Reversible operations (and git fetch/pull/clone) run \
            immediately. These ask the user first: deleting (rm, git \
            clean), overwriting or discarding (mv/cp onto an existing \
            file, git reset --hard, git restore/checkout of files, stash \
            drop, branch -D), publishing (git push), and writing outside \
            the working directory or into hidden paths (dotfiles, .git). \
            Always set `intent` to one short sentence in the user's \
            language saying exactly what happens — it is the question the \
            user sees when one of those applies. Prefer the `trash` tool \
            over rm so files stay recoverable. \
            One command per call — for several steps, call the tool \
            once per step. \
            Example: {"pipeline":[["mv","old.txt","new.txt"]]}.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "pipeline": [
                        "type": "array",
                        "description": "Exactly one stage: the command's argv array.",
                        "items": [
                            "type": "array",
                            "items": ["type": "string"],
                        ],
                    ],
                    "intent": [
                        "type": "string",
                        "description": "One plain-language sentence, in the user's language, describing exactly what will happen (what is deleted, overwritten or published). Shown to the user when the call needs approval.",
                    ],
                ],
                "required": ["pipeline"],
            ])
    }

    /// Why this pipeline needs the user's yes (first stage that does), or
    /// nil when every stage is recoverable and stays local.
    static func confirmationReason(_ pipeline: [[String]], cwd: String) -> String? {
        pipeline.lazy.compactMap { MutationRisk.reason(argv: $0, cwd: cwd) }.first
    }

    func confirmationRequest(arguments: [String: Any], cwd: String) -> ConfirmationRequest? {
        // A call that will be rejected must not ask the user first: the
        // yes would approve something that never runs.
        guard let pipeline = arguments["pipeline"] as? [[String]],
              (try? Self.prepare(pipeline)) != nil,
              let reason = Self.confirmationReason(pipeline, cwd: cwd) else { return nil }
        let command = Self.displayString(pipeline)
        let intent = (arguments["intent"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ConfirmationRequest(
            message: (intent?.isEmpty == false) ? intent! : "Run: \(command) — \(reason)",
            command: command)
    }

    func execute(arguments: [String: Any], cwd: String) async -> AgentToolResult {
        guard let rawStages = arguments["pipeline"] as? [[String]], !rawStages.isEmpty else {
            return AgentToolResult(
                ok: false,
                output: "missing pipeline (array of argv arrays)",
                display: "run_mutating_command: bad args")
        }
        let stages: [ProcessRunner.Stage]
        do {
            stages = try Self.prepare(rawStages)
        } catch let rejection as PolicyRejection {
            return reject(rejection.reason, display: Self.displayString(rawStages))
        } catch {
            return reject("\(error)", display: Self.displayString(rawStages))
        }

        // Remote git traffic (clone of a real repo, pull over a slow
        // link) can legitimately take minutes; local file operations
        // never should.
        let remoteSubcommands: Set<String> = ["fetch", "pull", "push", "clone"]
        let touchesRemote = rawStages.contains { argv in
            argv.first == "git"
                && (try? GitPolicy.invocation(Array(argv.dropFirst())))
                    .map { remoteSubcommands.contains($0.subcommand) } == true
        }
        let result = await ProcessRunner.run(
            pipeline: stages, cwd: cwd,
            timeout: touchesRemote ? 300 : 20, outputLimit: 8_000)
        return AgentToolResult(
            ok: result.exitCode == 0,
            output: result.output.isEmpty ? "(no output, exit \(result.exitCode))" : result.output,
            display: Self.displayString(rawStages))
    }

    /// Allowlist + policy check for every stage, producing what to exec.
    ///
    /// Exactly one stage. Pipeline stages run at the same time, and the
    /// confirmation check reads the filesystem before any of them starts:
    /// in `mkdir d | cp x/.envrc d` the check sees no `d` (so a plain
    /// file named d) while cp may run after mkdir and write `d/.envrc`.
    /// None of these binaries does anything useful with a pipe anyway.
    /// One command per call means each is checked against the filesystem
    /// every earlier call already left behind.
    static func prepare(_ rawStages: [[String]]) throws -> [ProcessRunner.Stage] {
        guard rawStages.count == 1 else {
            throw PolicyRejection(
                reason: "one command per call (got \(rawStages.count) stages) — call run_mutating_command once per step")
        }
        var stages: [ProcessRunner.Stage] = []
        for argv in rawStages {
            guard let first = argv.first, !first.isEmpty else {
                throw PolicyRejection(reason: "empty argv stage")
            }
            guard let path = ToolBinaries.resolve(first, allowlist: allowedBinaries) else {
                throw PolicyRejection(reason: "'\(first)' is not in the mutating allowlist")
            }
            guard first == "git" else {
                stages.append(.init(path: path, arguments: Array(argv.dropFirst())))
                continue
            }
            let invocation = try GitPolicy.invocation(Array(argv.dropFirst()))
            try GitPolicy.validateMutating(invocation)
            stages.append(.init(
                path: path,
                arguments: [invocation.subcommand] + invocation.arguments,
                environment: GitPolicy.hardeningEnvironment))
        }
        return stages
    }

    private func reject(_ reason: String, display: String) -> AgentToolResult {
        AgentToolResult(ok: false, output: "command rejected: \(reason)", display: "rejected: \(display) (\(reason))")
    }

    static func displayString(_ stages: [[String]]) -> String {
        stages.map { $0.joined(separator: " ") }.joined(separator: " | ")
    }
}

/// Create or overwrite a text file. Creating a visible file inside the
/// working directory is reversible-enough (the worst case is deleting
/// the new file) and runs freely; overwriting an EXISTING file destroys
/// its content, and writing outside the working directory or into a
/// hidden path can plant something that runs later — both ask first.
struct WriteFile: AgentTool {
    static let contentLimit = 256 * 1024

    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "write_file",
            description: """
            Create or overwrite a TEXT file with the given content. \
            Creating a new file in the working directory runs \
            immediately; overwriting an existing file, or writing outside \
            the working directory or into a hidden path, asks the user \
            first — set `intent` to one short sentence in the user's \
            language saying which file is written and why.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "File path, relative to cwd."],
                    "content": ["type": "string", "description": "Full file content."],
                    "intent": [
                        "type": "string",
                        "description": "When overwriting: plain-language sentence, user's language, shown for approval.",
                    ],
                ],
                "required": ["path", "content"],
            ])
    }

    func confirmationRequest(arguments: [String: Any], cwd: String) -> ConfirmationRequest? {
        guard let raw = arguments["path"] as? String, !raw.isEmpty else { return nil }
        let path = MutationRisk.resolved(raw, cwd: cwd, expandTilde: true)
        let newBytes = (arguments["content"] as? String)?.utf8.count ?? 0
        let intent = (arguments["intent"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback: String
        let command: String
        if FileManager.default.fileExists(atPath: path) {
            let oldBytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? nil
            fallback = "Overwrite \(raw) (\(oldBytes.map(String.init) ?? "?") bytes → \(newBytes) bytes)"
            command = "write_file \(raw) (\(newBytes) bytes, overwrites existing)"
        } else if let placement = MutationRisk.placementReason(for: raw, cwd: cwd, expandTilde: true) {
            fallback = "Create \(raw) — \(placement)"
            command = "write_file \(raw) (\(newBytes) bytes, new file)"
        } else {
            return nil
        }
        return ConfirmationRequest(
            message: (intent?.isEmpty == false) ? intent! : fallback,
            command: command)
    }

    func execute(arguments: [String: Any], cwd: String) async -> AgentToolResult {
        guard let raw = arguments["path"] as? String, !raw.isEmpty,
              let content = arguments["content"] as? String else {
            return AgentToolResult(ok: false, output: "need {path, content}", display: "write_file: bad args")
        }
        guard content.utf8.count <= Self.contentLimit else {
            return AgentToolResult(
                ok: false,
                output: "content too large (\(content.utf8.count) bytes, limit \(Self.contentLimit))",
                display: "write_file \(raw)")
        }
        // Same resolution as confirmationRequest, so what was approved is
        // what gets written.
        let path = MutationRisk.resolved(raw, cwd: cwd, expandTilde: true)
        let directory = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true)
            try content.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            return AgentToolResult(
                ok: false,
                output: "write failed: \(error.localizedDescription)",
                display: "write_file \(raw)")
        }
        return AgentToolResult(
            ok: true,
            output: "wrote \(content.utf8.count) bytes to \(path)",
            display: "write_file \(raw) (\(content.utf8.count) bytes)")
    }
}

/// Move files to the macOS Trash — recoverable, so it runs freely. The
/// preferred way for the agent to "delete" anything.
struct TrashItem: AgentTool {
    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "trash",
            description: """
            Move files or directories to the macOS Trash (recoverable via \
            Finder). ALWAYS prefer this over rm when the user asks to \
            delete or clean up something.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "paths": [
                        "type": "array",
                        "description": "Paths to trash, relative to cwd.",
                        "items": ["type": "string"],
                    ],
                ],
                "required": ["paths"],
            ])
    }

    func execute(arguments: [String: Any], cwd: String) async -> AgentToolResult {
        guard let raw = arguments["paths"] as? [String], !raw.isEmpty else {
            return AgentToolResult(ok: false, output: "need {paths: [...]}", display: "trash: bad args")
        }
        var trashed: [String] = []
        var failures: [String] = []
        for item in raw {
            let url = URL(fileURLWithPath: item, relativeTo: URL(fileURLWithPath: cwd))
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                trashed.append(item)
            } catch {
                failures.append("\(item): \(error.localizedDescription)")
            }
        }
        let display = "trash \(raw.joined(separator: " "))"
        if failures.isEmpty {
            return AgentToolResult(
                ok: true,
                output: "moved to Trash: \(trashed.joined(separator: ", "))",
                display: display)
        }
        return AgentToolResult(
            ok: trashed.isEmpty ? false : true,
            output: "trashed: \(trashed.joined(separator: ", ")); failed: \(failures.joined(separator: "; "))",
            display: display)
    }
}
