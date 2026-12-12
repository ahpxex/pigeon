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
            switch invocation.subcommand {
            case "clone":
                guard let paths = GitPolicy.clonePaths(invocation.arguments, cwd: cwd) else {
                    return "writes to a location that couldn't be determined"
                }
                return paths.lazy.compactMap {
                    placementReason(for: $0, cwd: cwd, landsDirectory: true)
                }.first
            case "mv":
                let paths = operands(invocation.arguments)
                guard paths.count >= 2 else { return nil }
                return transferReason(
                    sources: Array(paths.dropLast()), destination: paths.last!,
                    carrying: .physical, cwd: cwd)
            default:
                return nil
            }
        case "mv", "cp":
            return copyOrMoveReason(binary: binary, args: BSDArguments(args), cwd: cwd)
        case "ln":
            return linkReason(args: BSDArguments(args), cwd: cwd)
        case "touch":
            // -A/-d/-r/-t take a value (the reference file of -r is read,
            // not written).
            return BSDArguments(args, valueOptions: ["A", "d", "r", "t"]).operands
                .lazy.compactMap { placementReason(for: $0, cwd: cwd) }.first
        case "chmod":
            // First operand is the mode, and a mode can itself start with
            // "-" (`chmod -wx f`, `chmod -a <acl entry> f`): chmod takes a
            // dashed token whose first byte after "-" is a mode letter (or
            // "a") as the mode and stops reading options there. The ACL
            // forms -E/-C/-N/-i/-I take no mode: every operand is a file.
            let modeLetters = Set("rstuwxXgoa".utf8)
            let parsed = BSDArguments(args, isOption: { !modeLetters.contains(Array($0.utf8)[1]) })
            let files = parsed.flags.contains(where: "ECNiI".contains)
                ? parsed.operands[...] : parsed.operands.dropFirst()
            return files.lazy.compactMap { placementReason(for: $0, cwd: cwd) }.first
        default:
            return nil
        }
    }

    /// Why writing `path` needs confirmation regardless of what is
    /// there: it lands outside the working directory or somewhere that
    /// gets executed or read as configuration. `landsDirectory`: the
    /// write creates a directory there (clone, a moved or copied
    /// directory), which no inert name excuses.
    static func placementReason(
        for raw: String, cwd: String, expandTilde: Bool = false, landsDirectory: Bool = false
    ) -> String? {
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
        let components = relative.split(separator: "/").map(String.init)
        if let hidden = components.firstIndex(where: { $0.hasPrefix(".") }),
           !(hidden == components.count - 1 && !landsDirectory
             && isInertFile(named: components[hidden], at: target, following: false)) {
            return "writes to a hidden path (\(relative)) — dotfiles and .git can run code"
        }
        return nil
    }

    /// Hidden names that nothing executes or reads as configuration:
    /// Finder's per-folder view state, its localization marker, and the
    /// empty placeholders that keep a directory in git. Exact names only
    /// — `.gitignore`, `.gitattributes`, `.envrc` and every rc file are
    /// read by something and stay hidden writes.
    static let inertHiddenFileNames: Set<String> = [".DS_Store", ".localized", ".gitkeep", ".keep"]

    /// Whether `name` at `path` is an inert file: an exempt name, and
    /// whatever already exists there is a regular file (a directory or
    /// symlink with that name is not exempt). Nothing there yet: the
    /// write creates the file. `following`: judge what a symlink points
    /// at (cp -L copies the target as a plain file).
    private static func isInertFile(named name: String, at path: String, following: Bool) -> Bool {
        guard inertHiddenFileNames.contains(name) else { return false }
        var info = stat()
        let found = following ? stat(path, &info) : lstat(path, &info)
        return found != 0 || info.st_mode & S_IFMT == S_IFREG
    }

    // MARK: mv / cp / ln

    private static func copyOrMoveReason(binary: String, args: BSDArguments, cwd: String) -> String? {
        let paths = args.operands
        guard paths.count >= 2 else { return nil }
        let destination = paths.last!
        let sources = paths.dropLast()

        // mv always carries a directory's contents; cp only recursively.
        // cp copies what symlinks inside the tree point at when the last
        // of -H/-L/-P/-r/-a is -L or -r (macOS cp -r is -RL; -a is -RP;
        // -H follows only the operands, which are resolved anyway).
        let recursive = binary == "mv" || args.has("R") || args.has("r") || args.has("a")
        let followsLinks = binary == "cp" && [Character("L"), "r"].contains(args.last(of: "HLPra"))
        let carried: TreeWalk? = recursive ? (followsLinks ? .followingSymlinks : .physical) : nil
        if let placement = transferReason(
            sources: Array(sources), destination: destination, carrying: carried, cwd: cwd) {
            return placement
        }
        // -n: never overwrite (BSD mv/cp) — unless a later -f or -i
        // overrides it; the last of the three wins.
        if args.last(of: "nfi") == "n" { return nil }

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

    private static func linkReason(args flags: BSDArguments, cwd: String) -> String? {
        let paths = flags.operands
        guard let first = paths.first else { return nil }
        var link: String
        if paths.count == 1 {
            link = (first as NSString).lastPathComponent
        } else {
            link = paths.last!
            // An existing directory as the last operand gets the link
            // inside it, named after the target (-h/-n: a symlink to a
            // directory is replaced instead of entered).
            let path = (flags.has("h") || flags.has("n"))
                ? nonFollowingPath(link, cwd: cwd) : resolved(link, cwd: cwd)
            var isDirectory: ObjCBool = false
            if paths.count > 2
                || (FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                    && isDirectory.boolValue && !isSymlink(path)) {
                for target in paths.dropLast() {
                    let inside = (link as NSString)
                        .appendingPathComponent((target as NSString).lastPathComponent)
                    if let placement = placementReason(for: inside, cwd: cwd) { return placement }
                }
                link = (link as NSString).appendingPathComponent((first as NSString).lastPathComponent)
            }
        }
        if let placement = placementReason(for: link, cwd: cwd) { return placement }
        let linkPath = resolved(link, cwd: cwd)
        // ln refuses an existing name unless forced; -f/-F replace it.
        if (flags.has("f") || flags.has("F")),
           FileManager.default.fileExists(atPath: linkPath) || isSymlink(linkPath) {
            return "ln replaces existing \(link)"
        }
        return nil
    }

    /// How a carried directory tree is copied: as it is on disk (mv,
    /// git mv, cp -R/-P), or with every symlink inside replaced by what
    /// it points at (cp -L).
    private enum TreeWalk { case physical, followingSymlinks }

    /// Placement check for mv / cp / git mv: every path a source ends
    /// up at, not just the operand. Into an existing directory (or with
    /// several sources) each source lands at `destination/<its name>`
    /// — `cp x/.envrc .` writes `./.envrc` though "." looks harmless.
    /// A directory that is carried along brings its whole tree, so a
    /// hidden entry anywhere inside it (`.git/hooks`, `.envrc`) is a
    /// hidden write too. `carrying` is nil when directories aren't
    /// copied (plain cp).
    private static func transferReason(
        sources: [String], destination: String, carrying: TreeWalk?, cwd: String
    ) -> String? {
        // The operands are resolved through symlinks: a link to a
        // directory is checked as that directory, which covers cp -H and
        // at worst over-asks for mv of the link itself.
        func isDirectory(_ path: String) -> Bool {
            var flag: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
        }
        let intoDirectory = sources.count > 1 || isDirectory(resolved(destination, cwd: cwd))
        // Not into a directory means one source, landing at the operand.
        if let placement = placementReason(
            for: destination, cwd: cwd,
            landsDirectory: intoDirectory || sources.contains { isDirectory(resolved($0, cwd: cwd)) }) {
            return placement
        }
        for source in sources {
            let name = (source as NSString).lastPathComponent
            let sourcePath = resolved(source, cwd: cwd)
            let sourceIsDirectory = isDirectory(sourcePath)
            if intoDirectory,
               let placement = placementReason(
                   for: (destination as NSString).appendingPathComponent(name), cwd: cwd,
                   landsDirectory: sourceIsDirectory) {
                return placement
            }
            guard let walk = carrying, sourceIsDirectory else { continue }
            switch scanForHidden(in: sourcePath, walk: walk) {
            case .clean:
                continue
            case .unknown(let why):
                return "carries \(abbreviated(sourcePath)), which couldn't be checked for hidden files (\(why))"
            case .hidden(let entry):
                return "carries a hidden path (\(name)/\(entry)) — dotfiles and .git can run code"
            }
        }
        return nil
    }

    private enum TreeScan { case clean, hidden(String), unknown(String) }

    /// The first hidden entry (relative path) in a directory tree as the
    /// copy will see it; inert files (`.DS_Store`…) are skipped, and the
    /// scan goes on past them. Anything that stops the scan from seeing the
    /// whole tree — an unreadable directory, more entries than the cap —
    /// is `.unknown`, so the caller asks rather than calling it clean.
    /// Following symlinks, a directory reached twice (a loop, or two
    /// links to one place) is scanned once: its names are the same.
    private static func scanForHidden(in root: String, walk: TreeWalk) -> TreeScan {
        let limit = 50_000
        var pending = [""]
        var visited: Set<[UInt64]> = []
        var info = stat()
        if stat(root, &info) == 0 { visited.insert([UInt64(info.st_dev), UInt64(info.st_ino)]) }
        var seen = 0
        while let relative = pending.popLast() {
            let directory = relative.isEmpty ? root : root + "/" + relative
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: directory)
            } catch {
                return .unknown("can't read \(relative.isEmpty ? "it" : relative)")
            }
            for name in names {
                let child = relative.isEmpty ? name : relative + "/" + name
                let path = root + "/" + child
                let following = walk == .followingSymlinks
                if name.hasPrefix(".") {
                    var entry = stat()
                    let exists = (following ? stat(path, &entry) : lstat(path, &entry)) == 0
                    guard exists, isInertFile(named: name, at: path, following: following) else {
                        return .hidden(child)
                    }
                }
                seen += 1
                if seen >= limit { return .unknown("more than \(limit) entries") }
                // Gone, or (following) a dangling link: cp copies nothing
                // from it either.
                let found = following ? stat(path, &info) : lstat(path, &info)
                guard found == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
                if visited.insert([UInt64(info.st_dev), UInt64(info.st_ino)]).inserted {
                    pending.append(child)
                }
            }
        }
        return .clean
    }

    /// `resolved` without following a symlink in the last component.
    private static func nonFollowingPath(_ raw: String, cwd: String) -> String {
        let absolute = raw.hasPrefix("/") ? raw : cwd + "/" + raw
        let parent = resolved((absolute as NSString).deletingLastPathComponent, cwd: cwd)
        return (parent as NSString).appendingPathComponent((absolute as NSString).lastPathComponent)
    }

    /// argv as the BSD file tools (mv, cp, ln, touch, chmod) read it:
    /// getopt without permutation, so options end at `--` or at the
    /// first operand, and everything after that is an operand even when
    /// it starts with "-" (`cp -R a -dir dest` copies `-dir`). Flags
    /// are kept in order because for several of them the last one wins
    /// (-n/-f/-i, -H/-L/-P).
    ///
    /// Clusters are read byte by byte, as getopt does: a Swift Character
    /// is a grapheme, so "-r" followed by a combining mark would be one
    /// letter here but two option bytes to the tool. A non-ASCII byte is
    /// recorded as U+FFFD (the tools reject it as an unknown option).
    private struct BSDArguments {
        private(set) var flags: [Character] = []
        private(set) var operands: [String] = []

        /// `valueOptions`: letters that take a value (the rest of the
        /// cluster, or the next token). `isOption`: whether a token
        /// starting with "-" is an option cluster rather than an operand.
        init(_ args: [String], valueOptions: Set<Character> = [],
             isOption: (String) -> Bool = { _ in true }) {
            var index = 0
            scan: while index < args.count {
                let token = args[index]
                let bytes = Array(token.utf8)
                if token == "--" { index += 1; break }
                guard bytes.count > 1, bytes[0] == UInt8(ascii: "-"), isOption(token) else { break }
                index += 1
                for position in 1..<bytes.count {
                    let letter: Character = bytes[position] < 0x80
                        ? Character(Unicode.Scalar(bytes[position])) : "\u{FFFD}"
                    flags.append(letter)
                    if valueOptions.contains(letter) {
                        // "-tVALUE" carries it inline; "-t VALUE" in the next token.
                        if position == bytes.count - 1 { index += 1 }
                        continue scan
                    }
                }
            }
            operands = index < args.count ? Array(args[index...]) : []
        }

        func has(_ letter: Character) -> Bool { flags.contains(letter) }

        /// Which of `letters` appears last, if any.
        func last(of letters: String) -> Character? {
            flags.last { letters.contains($0) }
        }
    }

    // MARK: Path helpers

    /// Positional operands of a git subcommand: git's option parser
    /// accepts options anywhere, so dashed tokens are skipped until `--`.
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
