import Foundation

/// Which transcript file Pigeon may read for a session.
///
/// The path comes from a hook report, and anything that can run as the
/// user could send one; reading it means showing its contents on the
/// phone. So it's only taken when it is where the agent keeps transcripts
/// (`root`, after resolving every symbolic link) and named after the
/// session the report is about. It is not followed if it is itself a
/// symbolic link (also checked when it's opened: `O_NOFOLLOW`).
public enum TranscriptLocation {
    /// The transcript's path, resolved, or nil when Pigeon must not read
    /// it. The file needn't exist yet (Claude Code writes it with the
    /// first message); its directory must.
    public static func validated(path: String, sessionID: String, root: URL) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard path.hasPrefix("/"), !sessionID.isEmpty, sessionID.count <= 128,
              !sessionID.hasPrefix("."),
              sessionID.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) })
        else { return nil }
        let url = URL(fileURLWithPath: path)
        let name = sessionID + ".jsonl"
        guard url.lastPathComponent == name,
              let directory = resolved(url.deletingLastPathComponent().path),
              let base = resolved(root.path),
              directory.hasPrefix(base == "/" ? "/" : base + "/")
        else { return nil }
        let file = directory + "/" + name
        var info = stat()
        if lstat(file, &info) == 0, info.st_mode & S_IFMT != S_IFREG { return nil }
        return URL(fileURLWithPath: file)
    }

    private static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
