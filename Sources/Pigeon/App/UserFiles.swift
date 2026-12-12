import Foundation

/// Reading and rewriting files that belong to the user (the kernel
/// config, coding agents' settings). The rules are conservative:
///
/// - A file that exists but can't be read is an error, never "empty" —
///   callers that rewrite a file from its old contents would otherwise
///   replace it with only their own part.
/// - A symlinked file (dotfiles managed by stow, chezmoi, a git repo…) is
///   updated at its target; the link itself stays.
/// - The file keeps its permission bits.
/// - A write that wouldn't change the bytes doesn't happen.
enum UserFiles {
    struct Unreadable: LocalizedError {
        var url: URL
        var reason: String
        var errorDescription: String? { "\(UserFiles.displayPath(url)) \(reason)" }
    }

    static func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// The file's bytes, or nil when it doesn't exist.
    static func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw Unreadable(url: url, reason: "couldn't be read (\(error.localizedDescription))")
        }
    }

    /// The file as UTF-8 text, or nil when it doesn't exist.
    static func readTextIfPresent(_ url: URL) throws -> String? {
        guard let data = try readIfPresent(url) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else {
            throw Unreadable(url: url, reason: "isn't UTF-8 text")
        }
        return text
    }

    /// Atomic replace at the symlink's final target, keeping the existing
    /// permission bits. Skips the write when the content is unchanged.
    static func write(_ data: Data, to url: URL) throws {
        let target = try resolvedLink(url)
        let fm = FileManager.default
        let existing = try? fm.attributesOfItem(atPath: target.path)
        if existing != nil, (try? Data(contentsOf: target)) == data { return }
        try fm.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        if let mode = existing?[.posixPermissions] {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path)
        }
    }

    /// Follows a chain of symlinks at `url` itself (not its parent
    /// directories, which an in-place write goes through anyway). A
    /// dangling link resolves to where it points, so the file is created
    /// there instead of replacing the link.
    static func resolvedLink(_ url: URL) throws -> URL {
        let fm = FileManager.default
        var current = url
        for _ in 0..<32 {
            guard let attributes = try? fm.attributesOfItem(atPath: current.path),
                  attributes[.type] as? FileAttributeType == .typeSymbolicLink
            else { return current }
            let destination = try fm.destinationOfSymbolicLink(atPath: current.path)
            current = destination.hasPrefix("/")
                ? URL(fileURLWithPath: destination)
                : current.deletingLastPathComponent().appendingPathComponent(destination)
            current = current.standardizedFileURL
        }
        throw Unreadable(url: url, reason: "is a symlink loop")
    }
}
