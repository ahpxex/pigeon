import Foundation

/// The built-in micro-task toolset: read-only inspection plus mutating
/// tools gated per call (MutationRisk), all relative to the caller's
/// working directory.
enum BuiltinTools {
    static let all: [AgentTool] = [
        RunReadOnlyCommand(),
        ListDirectory(),
        ReadFileHead(),
        RunMutatingCommand(),
        WriteFile(),
        TrashItem(),
    ]

    static func tool(named name: String) -> AgentTool? {
        all.first { $0.spec.name == name }
    }
}

/// Shared binary resolution: allowlisted bare names only, resolved to
/// absolute paths from fixed directories. Never honors a caller path.
enum ToolBinaries {
    static let searchDirs = [
        "/bin", "/usr/bin", "/sbin", "/usr/sbin",
        "/opt/homebrew/bin", "/usr/local/bin",
    ]

    static func resolve(_ name: String, allowlist: [String]) -> String? {
        guard allowlist.contains(name), !name.contains("/") else { return nil }
        for dir in searchDirs {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

/// Run a read-only command as a structured argv pipeline — never through
/// a shell. Because the model passes argv arrays (not a string we parse),
/// there is no shell metacharacter, quoting, or injection surface at all:
/// each element is one exec argument, verbatim. The allowlist and
/// per-binary flag rejection are defense-in-depth on top of that.
struct RunReadOnlyCommand: AgentTool {
    /// Binary name → absolute path (first match wins). Only these run.
    /// Several have write or exec modes (git config, curl -o, find
    /// -exec…); `ReadOnlyPolicies` admits only their reading forms.
    /// Network reads — HTTP via curl, DNS lookups, ping — are allowed:
    /// they leave this machine's state untouched.
    static let allowedBinaries: [String] = [
        "ls", "find", "du", "df", "file", "stat", "wc", "head", "tail",
        "cat", "grep", "ps", "lsof", "whoami", "id", "date", "uname",
        "which", "pwd", "uptime", "sw_vers", "mdfind", "codesign",
        "git", "tree",
        "curl", "ping", "dig", "host", "nslookup", "whois", "netstat",
        "traceroute",
    ]

    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "run_command",
            description: """
            Run a READ-ONLY command in the user's working directory. Pass \
            argv as arrays (no shell). Allowed binaries: \
            \(Self.allowedBinaries.sorted().joined(separator: ", ")). \
            For a pipeline, list multiple stages. Network reads are fine \
            (curl an API, dig a domain, ping a host) but anything that \
            writes local files, deletes, or installs is rejected — for \
            curl that means no -o/-O style output flags; its response \
            body comes back as tool output. \
            Examples: {"pipeline":[["lsof","-i",":3000"]]} or \
            {"pipeline":[["curl","-s","https://api.example.com/status"]]}.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "pipeline": [
                        "type": "array",
                        "description": "Stages; each stage is an argv array. Stages are piped left to right.",
                        "items": [
                            "type": "array",
                            "items": ["type": "string"],
                        ],
                    ],
                ],
                "required": ["pipeline"],
            ])
    }

    func execute(arguments: [String: Any], cwd: String) async -> AgentToolResult {
        guard let rawStages = arguments["pipeline"] as? [[String]], !rawStages.isEmpty else {
            return AgentToolResult(ok: false, output: "missing pipeline (array of argv arrays)", display: "run_command: bad args")
        }
        var stages: [ProcessRunner.Stage] = []
        for argv in rawStages {
            guard let first = argv.first, !first.isEmpty else {
                return reject("empty argv stage", display: "run_command")
            }
            guard let path = Self.resolve(first) else {
                return reject("'\(first)' is not in the read-only allowlist", display: displayString(rawStages))
            }
            do {
                let prepared = try ReadOnlyPolicies.prepare(argv)
                stages.append(.init(path: path, arguments: prepared.arguments, environment: prepared.environment))
            } catch let rejection as PolicyRejection {
                return reject(rejection.reason, display: displayString(rawStages))
            } catch {
                return reject("\(error)", display: displayString(rawStages))
            }
        }

        // Network lookups get more slack than local reads: a slow API or
        // a far-away host is normal, a slow `ls` is not.
        let networkBinaries: Set<String> = [
            "curl", "ping", "dig", "host", "nslookup", "whois", "traceroute",
        ]
        let touchesNetwork = rawStages.contains { argv in
            argv.first.map(networkBinaries.contains) == true
                || (argv.first == "git"
                    && (try? GitPolicy.invocation(Array(argv.dropFirst())))?.subcommand == "ls-remote")
        }
        let result = await ProcessRunner.run(
            pipeline: stages, cwd: cwd,
            timeout: touchesNetwork ? 30 : 10, outputLimit: 8_000)
        return AgentToolResult(
            ok: result.exitCode == 0,
            output: result.output.isEmpty ? "(no output, exit \(result.exitCode))" : result.output,
            display: displayString(rawStages))
    }

    private func reject(_ reason: String, display: String) -> AgentToolResult {
        AgentToolResult(ok: false, output: "command rejected: \(reason)", display: "rejected: \(display) (\(reason))")
    }

    private func displayString(_ stages: [[String]]) -> String {
        stages.map { $0.joined(separator: " ") }.joined(separator: " | ")
    }

    /// Absolute path for an allowlisted binary, or nil if not allowed /
    /// not found. Never honors a caller-supplied path.
    static func resolve(_ name: String) -> String? {
        ToolBinaries.resolve(name, allowlist: allowedBinaries)
    }
}

struct ListDirectory: AgentTool {
    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "list_dir",
            description: "List a directory's entries with sizes. Defaults to the working directory.",
            parameters: [
                "type": "object",
                "properties": [
                    "path": [
                        "type": "string",
                        "description": "Directory to list; relative paths resolve against cwd.",
                    ],
                ],
            ])
    }

    func execute(arguments: [String: Any], cwd: String) async -> AgentToolResult {
        let raw = arguments["path"] as? String ?? "."
        let path = URL(fileURLWithPath: raw, relativeTo: URL(fileURLWithPath: cwd)).path
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: path) else {
            return AgentToolResult(ok: false, output: "cannot list \(path)", display: "list_dir \(raw)")
        }
        var lines: [String] = []
        for entry in entries.sorted().prefix(200) {
            let full = (path as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: full, isDirectory: &isDir)
            if isDir.boolValue {
                lines.append("\(entry)/")
            } else {
                let size = (try? fm.attributesOfItem(atPath: full)[.size] as? Int) ?? nil
                lines.append("\(entry)\t\(size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "")")
            }
        }
        if entries.count > 200 { lines.append("… (\(entries.count - 200) more)") }
        return AgentToolResult(
            ok: true,
            output: lines.isEmpty ? "(empty directory)" : lines.joined(separator: "\n"),
            display: "list_dir \(raw) (\(entries.count) entries)")
    }
}

struct ReadFileHead: AgentTool {
    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "read_file",
            description: "Read the first N lines of a text file (default 60, max 400).",
            parameters: [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "File path, relative to cwd."],
                    "lines": ["type": "integer", "description": "How many lines from the top."],
                ],
                "required": ["path"],
            ])
    }

    func execute(arguments: [String: Any], cwd: String) async -> AgentToolResult {
        guard let raw = arguments["path"] as? String else {
            return AgentToolResult(ok: false, output: "missing path", display: "read_file: missing path")
        }
        let limit = min(max(arguments["lines"] as? Int ?? 60, 1), 400)
        let path = URL(fileURLWithPath: raw, relativeTo: URL(fileURLWithPath: cwd)).path
        let display = "read_file \(raw)"
        switch Self.head(of: path, lines: limit) {
        case .failure(let reason):
            return AgentToolResult(ok: false, output: "cannot read \(path): \(reason)", display: display)
        case .success(let text):
            return AgentToolResult(ok: true, output: text, display: display)
        }
    }

    /// At most this much of the file is read: 400 lines of anything
    /// reasonable fit, and a multi-GB log must not be loaded whole.
    static let readLimit = 256 * 1024
    /// What the model is shown, at most: the line limit alone lets one
    /// minified line carry the whole 256 KB read into the context.
    static let maxCharacters = 16_000

    enum ReadError: Error, CustomStringConvertible {
        case reason(String)
        var description: String {
            switch self { case .reason(let text): return text }
        }
    }

    /// The first `lines` lines, decoded leniently (invalid UTF-8 shows
    /// as U+FFFD instead of failing the whole read), with a note when
    /// the file goes on. Binary files are described, not dumped.
    static func head(of path: String, lines limit: Int) -> Result<String, ReadError> {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .failure(.reason("no such file"))
        }
        if isDirectory.boolValue { return .failure(.reason("it's a directory (use list_dir)")) }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return .failure(.reason("permission denied"))
        }
        defer { try? handle.close() }
        let data: Data
        do {
            data = try handle.read(upToCount: readLimit) ?? Data()
        } catch {
            return .failure(.reason(error.localizedDescription))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? data.count
        if data.prefix(8192).contains(0) {
            return .success("(binary file, \(size) bytes; not shown)")
        }
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: "\n")
        let truncatedRead = size > data.count
        if truncatedRead, lines.count > 1 { lines.removeLast() }  // cut mid-line
        if text.hasSuffix("\n"), !truncatedRead { lines.removeLast() }
        var head = lines.prefix(limit).joined(separator: "\n")
        var notes: [String] = []
        if head.count > maxCharacters {
            head = String(head.prefix(maxCharacters))
            notes.append("cut at \(maxCharacters) characters")
        }
        if truncatedRead {
            notes.append("\(size) bytes total")
        } else if lines.count > limit || !notes.isEmpty {
            notes.append("\(lines.count) line\(lines.count == 1 ? "" : "s") total")
        }
        if truncatedRead, notes.count == 1 {
            notes.append("showing the first \(min(limit, lines.count)) lines")
        }
        return .success(notes.isEmpty ? head : head + "\n… (\(notes.joined(separator: "; ")))")
    }
}

