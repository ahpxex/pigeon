import Foundation

/// The transcript formats Pigeon reads, one per coding agent, named by
/// the `source` its hook reports carry.
public enum TranscriptFormat: String, CaseIterable, Sendable {
    /// `~/.claude/projects/<project>/<session>.jsonl`
    case claudeCode = "claude-code"
    /// `~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<session>.jsonl`
    case codex

    /// Where the agent keeps transcripts by default. (`CLAUDE_CONFIG_DIR`
    /// and `CODEX_HOME` move them; those sessions aren't read.)
    public func defaultRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        switch self {
        case .claudeCode: home.appendingPathComponent(".claude/projects")
        case .codex: home.appendingPathComponent(".codex/sessions")
        }
    }

    public func makeReader() -> TranscriptReader {
        switch self {
        case .claudeCode: ClaudeTranscript()
        case .codex: CodexTranscript()
        }
    }

    /// Whether `name` is this format's file for `sessionID`.
    func names(_ name: String, session sessionID: String) -> Bool {
        switch self {
        case .claudeCode:
            return name == sessionID + ".jsonl"
        case .codex:
            let suffix = "-" + sessionID + ".jsonl"
            return name.hasPrefix("rollout-") && name.hasSuffix(suffix)
                && name.count > "rollout-".count + suffix.count
        }
    }
}

/// A transcript Pigeon may read: the file and how to read it.
public struct TranscriptSource: Hashable, Sendable {
    public let url: URL
    public let format: TranscriptFormat
}

/// Which transcript file Pigeon may read for a session.
///
/// The path comes from a hook report, and anything that can run as the
/// user could send one; reading it means showing its contents on the
/// phone. So it's only taken when it is where the agent keeps transcripts
/// (`root`, after resolving every symbolic link) and named after the
/// session the report is about. It is not followed if it is itself a
/// symbolic link (also checked when it's opened: `O_NOFOLLOW`).
public enum TranscriptLocation {
    /// The transcript, its path resolved, or nil when Pigeon must not
    /// read it. The file needn't exist yet (Claude Code writes it with
    /// the first message); its directory must.
    public static func validated(path: String, sessionID: String, format: TranscriptFormat,
                                 root: URL) -> TranscriptSource? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard path.hasPrefix("/"), !sessionID.isEmpty, sessionID.count <= 128,
              !sessionID.hasPrefix("."),
              sessionID.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) })
        else { return nil }
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard format.names(name, session: sessionID),
              let directory = resolved(url.deletingLastPathComponent().path),
              let base = resolved(root.path),
              directory.hasPrefix(base == "/" ? "/" : base + "/")
        else { return nil }
        let file = directory + "/" + name
        var info = stat()
        if lstat(file, &info) == 0, info.st_mode & S_IFMT != S_IFREG { return nil }
        return TranscriptSource(url: URL(fileURLWithPath: file), format: format)
    }

    private static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
