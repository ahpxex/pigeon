import Foundation

/// What a transcript file goes on from, read from its first line.
public enum TranscriptBase: Equatable, Sendable {
    /// The file holds the whole conversation (as far as it goes).
    case none
    /// The conversation before this file is the first `end` bytes of
    /// `url`, which may itself go on from another.
    case file(URL, end: off_t)
    /// The file goes on from history Pigeon can't read (missing, or not
    /// where it may be read): what's before it is unknown.
    case unreadable
}

extension TranscriptSource {
    /// What `file` (this transcript, or one of the files it goes on
    /// from) continues, given its first line.
    public func base(after firstLine: Data, of file: URL) -> TranscriptBase {
        switch format {
        // pi's /fork and /clone copy the path into the new file.
        case .claudeCode, .pi: .none
        case .codex: CodexHistory.base(after: firstLine, of: file, root: root)
        }
    }
}

/// Codex's rewinds. Rewinding keeps the session id but goes on in a new
/// rollout, `rollout-<time>-<session>_<thread>.jsonl`, whose
/// `session_meta` names the history it keeps: `history_base` is the
/// thread it came from (the session id for the session's first rollout)
/// and how many bytes of that rollout are kept (`end_byte_offset`, at a
/// line break). Rewinding to the first prompt keeps nothing and has no
/// base; a rewind to a prompt kept from further back names the rollout
/// that holds it, not the one in between. `codex fork` starts a new
/// session the same way, from the forked session's rollout
/// (`forked_from_id`). The kept part may be in another day's folder, so
/// it's looked for under the whole sessions root — measured on Codex
/// 0.177.4.
enum CodexHistory {
    static func base(after firstLine: Data, of file: URL, root: URL) -> TranscriptBase {
        guard let entry = (try? JSONSerialization.jsonObject(with: firstLine)) as? [String: Any],
              entry["type"] as? String == "session_meta",
              let meta = entry["payload"] as? [String: Any],
              let base = meta["history_base"] as? [String: Any]
        else { return .none }
        // The rollout says which session it's of; that must be the one
        // its name is bound to. Its base is that session's, or the forked
        // session's.
        guard let own = meta["id"] as? String, TranscriptFormat.codexThread(file.lastPathComponent, session: own) != nil,
              let thread = base["thread_id"] as? String, let end = (base["end_byte_offset"] as? NSNumber)?.int64Value,
              end > 0
        else { return .unreadable }
        let sessions = [own] + [meta["forked_from_id"] as? String].compactMap { $0 }.filter { $0 != own }
        guard let url = sessions.lazy.compactMap({ locate(thread: thread, session: $0, near: file, root: root) }).first
        else { return .unreadable }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= end else { return .unreadable }
        return .file(url, end: off_t(end))
    }

    /// The rollout of `sessionID` holding `thread`, under `root`: next to
    /// `file` first, then anywhere under the root.
    static func locate(thread: String, session sessionID: String, near file: URL, root: URL) -> URL? {
        func holds(_ name: String) -> Bool { TranscriptFormat.codexThread(name, session: sessionID) == thread }
        let nearby = file.deletingLastPathComponent()
        if let names = try? FileManager.default.contentsOfDirectory(atPath: nearby.path),
           let name = names.filter(holds).sorted().first,
           let found = validated(nearby.appendingPathComponent(name), session: sessionID, root: root) {
            return found
        }
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return nil }
        var matches: [URL] = []
        for case let url as URL in walker where holds(url.lastPathComponent) { matches.append(url) }
        for url in matches.sorted(by: { $0.path < $1.path }) {
            if let found = validated(url, session: sessionID, root: root) { return found }
        }
        return nil
    }

    /// The same checks as the transcript itself (TranscriptLocation).
    private static func validated(_ url: URL, session sessionID: String, root: URL) -> URL? {
        TranscriptLocation.validated(path: url.path, sessionID: sessionID, format: .codex, root: root)
            .flatMap { FileManager.default.fileExists(atPath: $0.url.path) ? $0.url : nil }
    }
}
