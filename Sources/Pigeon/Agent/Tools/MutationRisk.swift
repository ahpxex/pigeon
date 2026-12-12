import Foundation

/// Which mutating calls need the user's yes. The rule, in one line: ask
/// when the call destroys data with no way back, publishes beyond this
/// machine, or plants something that runs on its own later.
///
/// - Destroys: rm; mv/cp/ln onto an existing target; the git cases in
///   `GitPolicy.confirmationReason`.
/// - Publishes: git push.
/// - Plants: any write outside the working directory, into a hidden
///   path below it (dotfiles, `.git/`, `.ssh/`), or into
///   ~/Library/LaunchAgents. Those are where shells, git and launchd
///   pick things up and execute them; inside the working directory,
///   visible files are just files.
enum MutationRisk {
    /// Reason the argv stage needs confirmation, or nil.
    static func reason(argv: [String], cwd: String) -> String? {
        guard let binary = argv.first else { return nil }
        let args = Array(argv.dropFirst())
        switch binary {
        case "rm":
            return "permanently deletes files"
        case "git":
            guard let invocation = try? GitPolicy.invocation(args) else { return nil }
            if let reason = GitPolicy.confirmationReason(invocation, cwd: cwd) { return reason }
            // Subcommands that write to paths they're given: everything
            // clone creates (including the directory it names itself),
            // git mv's paths.
            let placed: [String]
            switch invocation.subcommand {
            case "clone":
                guard let paths = GitPolicy.clonePaths(invocation.arguments, cwd: cwd) else {
                    return "writes to a location that couldn't be determined"
                }
                placed = paths
            case "mv": placed = operands(invocation.arguments)
            default: placed = []
            }
            return placed.lazy.compactMap { placementReason(for: $0, cwd: cwd) }.first
        case "mv", "cp":
            return copyOrMoveReason(binary: binary, args: args, cwd: cwd)
        case "ln":
            return linkReason(args: args, cwd: cwd)
        case "touch":
            return operands(args).lazy.compactMap { placementReason(for: $0, cwd: cwd) }.first
        case "chmod":
            // First operand is the mode.
            return operands(args).dropFirst().lazy.compactMap { placementReason(for: $0, cwd: cwd) }.first
        default:
            return nil
        }
    }

    /// Why writing `path` needs confirmation regardless of what is
    /// there: it lands outside the working directory or somewhere that
    /// gets executed or read as configuration.
    static func placementReason(for raw: String, cwd: String, expandTilde: Bool = false) -> String? {
        // All three go through the same physical resolution (symlinks,
        // true case), so plain prefix comparison is exact.
        let target = resolved(raw, cwd: cwd, expandTilde: expandTilde)
        let base = resolved(cwd, cwd: cwd)
        let home = resolved(NSHomeDirectory(), cwd: cwd)

        if target.hasPrefix(home + "/Library/LaunchAgents/") || target == home + "/Library/LaunchAgents" {
            return "writes into ~/Library/LaunchAgents (runs at login)"
        }
        guard let relative = relativePath(target, under: base) else {
            return "writes outside the working directory (\(abbreviated(target)))"
        }
        if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            return "writes to a hidden path (\(relative)) — dotfiles and .git can run code"
        }
        return nil
    }

    // MARK: mv / cp / ln

    private static func copyOrMoveReason(binary: String, args: [String], cwd: String) -> String? {
        let paths = operands(args)
        guard paths.count >= 2 else { return nil }
        let flags = ShortFlagView(args)
        let destination = paths.last!
        let sources = paths.dropLast()

        if let placement = placementReason(for: destination, cwd: cwd) { return placement }
        // -n: never overwrite (BSD mv/cp); nothing can be destroyed.
        if flags.has(short: "n") { return nil }

        let destinationPath = resolved(destination, cwd: cwd)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: destinationPath, isDirectory: &isDirectory)
        if exists, isDirectory.boolValue {
            for source in sources {
                let inside = (destinationPath as NSString)
                    .appendingPathComponent((source as NSString).lastPathComponent)
                if FileManager.default.fileExists(atPath: inside) {
                    return "\(binary) overwrites existing \(abbreviated(inside))"
                }
            }
            return nil
        }
        return exists ? "\(binary) overwrites existing \(destination)" : nil
    }

    private static func linkReason(args: [String], cwd: String) -> String? {
        let paths = operands(args)
        guard let first = paths.first else { return nil }
        let link: String
        if paths.count == 1 {
            link = (first as NSString).lastPathComponent
        } else {
            link = paths.last!
        }
        if let placement = placementReason(for: link, cwd: cwd) { return placement }
        let flags = ShortFlagView(args)
        let linkPath = resolved(link, cwd: cwd)
        // ln refuses an existing name unless forced; -f/-F replace it.
        if (flags.has(short: "f") || flags.has(short: "F")),
           FileManager.default.fileExists(atPath: linkPath) || isSymlink(linkPath) {
            return "ln replaces existing \(link)"
        }
        return nil
    }

    // MARK: Path helpers

    /// Positional operands (BSD tools take options first; `--` ends them).
    private static func operands(_ args: [String]) -> [String] {
        var result: [String] = []
        var endOfOptions = false
        for token in args {
            if endOfOptions { result.append(token); continue }
            if token == "--" { endOfOptions = true; continue }
            if token.hasPrefix("-"), token != "-" { continue }
            result.append(token)
        }
        return result
    }

    /// Where a write to `raw` really lands. argv operands never get `~`
    /// expanded (no shell runs them, so `~` is a literal directory name);
    /// tool arguments the tool itself resolves (write_file) do.
    static func resolved(_ raw: String, cwd: String, expandTilde: Bool = false) -> String {
        let expanded = expandTilde ? (raw as NSString).expandingTildeInPath : raw
        let absolute = expanded.hasPrefix("/") ? expanded : cwd + "/" + expanded
        return physicalPath(absolute)
    }

    /// realpath(3) that tolerates what a write meets: a missing tail is
    /// kept as given, and a symlink is followed even when its target
    /// doesn't exist yet — a dangling `notes.txt -> ~/.zshrc` is where
    /// writing `notes.txt` creates a file. `..` applies to the physical
    /// parent (after symlinks), as the kernel does. The existing prefix
    /// gets its true on-disk case, so case-insensitive APFS can't make
    /// `library/launchagents` differ from `Library/LaunchAgents`.
    private static func physicalPath(_ absolute: String) -> String {
        var pending = absolute.split(separator: "/").map(String.init)
        var result = "/"
        var symlinkHops = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                result = (result as NSString).deletingLastPathComponent
                continue
            }
            let candidate = (result as NSString).appendingPathComponent(component)
            var info = stat()
            guard lstat(candidate, &info) == 0 else {
                result = candidate  // doesn't exist (yet)
                continue
            }
            if info.st_mode & S_IFMT == S_IFLNK, symlinkHops < 40,
               let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                symlinkHops += 1
                if target.hasPrefix("/") { result = "/" }
                pending = target.split(separator: "/").map(String.init) + pending
                continue
            }
            result = candidate
        }
        return withTrueCase(result)
    }

    /// Replace the deepest existing prefix with the path the filesystem
    /// reports for it (F_GETPATH), keeping the not-yet-existing tail.
    private static func withTrueCase(_ path: String) -> String {
        var existing = path
        var tail: [String] = []
        var info = stat()
        while existing != "/", lstat(existing, &info) != 0 {
            tail.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        var canonical = existing
        let fd = open(existing, O_EVTONLY | O_NOFOLLOW | O_SYMLINK)
        if fd >= 0 {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(fd, F_GETPATH, &buffer) == 0 {
                canonical = String(cString: buffer)
            }
            close(fd)
        }
        for component in tail { canonical = (canonical as NSString).appendingPathComponent(component) }
        return canonical
    }

    private static func relativePath(_ path: String, under base: String) -> String? {
        if path == base { return "" }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    private static func isSymlink(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}
