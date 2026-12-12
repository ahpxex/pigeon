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
            return GitPolicy.confirmationReason(invocation, cwd: cwd)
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

    /// Absolute, standardized path with symlinks resolved in the longest
    /// existing ancestor — so `link-to-home/.zshrc` is judged by where it
    /// really lands. argv operands never get `~` expanded (no shell runs
    /// them, so `~` is a literal directory name); tool arguments that
    /// the tool itself resolves (write_file) do.
    static func resolved(_ raw: String, cwd: String, expandTilde: Bool = false) -> String {
        let expanded = expandTilde ? (raw as NSString).expandingTildeInPath : raw
        let absolute = URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: cwd))
            .standardizedFileURL.path
        var existing = absolute
        var tail: [String] = []
        while !existing.isEmpty, existing != "/", !FileManager.default.fileExists(atPath: existing) {
            tail.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        var base = URL(fileURLWithPath: existing).resolvingSymlinksInPath().path
        for component in tail { base = (base as NSString).appendingPathComponent(component) }
        return base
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
