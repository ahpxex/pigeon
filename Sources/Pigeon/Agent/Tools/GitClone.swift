import Foundation

/// `git clone` is the one mutating git call that writes wherever it's
/// told, so its options are an exact allowlist (not just the exec-option
/// denylist the other mutating subcommands get) and the places it
/// writes are computed the way git computes them.
///
/// `--separate-git-dir` is deliberately absent: it puts a git directory
/// (whose `config` can name programs to run) at a visible path, where
/// the hidden-path rule can't see it, linked from the work tree's
/// `.git` file so git would obey it. `--bare`/`--mirror` stay: a bare
/// repository is never discovered implicitly (safe.bareRepository).
extension GitPolicy {
    static let cloneSpec = OptionSpec(
        longFlags: [
            "bare", "mirror", "no-checkout", "single-branch", "no-single-branch",
            "tags", "no-tags", "shallow-submodules", "no-shallow-submodules",
            "remote-submodules", "no-remote-submodules", "no-recurse-submodules",
            "sparse", "quiet", "verbose", "progress", "no-progress", "local",
            "no-local", "no-hardlinks", "shared", "dissociate",
            "also-filter-submodules", "reject-shallow", "no-reject-shallow",
            "ipv4", "ipv6",
        ],
        longValued: [
            "depth", "branch", "origin", "filter", "shallow-since",
            "shallow-exclude", "jobs", "reference", "reference-if-able",
            "revision",
        ],
        longOptionalValue: ["recurse-submodules"],
        shortFlags: ["n", "q", "v", "l", "s", "4", "6"],
        shortValued: ["b", "o", "j"])

    static func validateClone(_ arguments: [String]) throws {
        let parsed = try OptionParser.parse(arguments, spec: cloneSpec, program: "git clone")
        guard (1...2).contains(parsed.positionals.count) else {
            throw PolicyRejection(reason: "git clone takes a repository and an optional directory")
        }
    }

    /// The path `git clone` creates: the directory operand, or the name
    /// git derives from the repository when there is none. nil when that
    /// can't be worked out — the caller must then treat the write as
    /// unknown.
    static func clonePaths(_ arguments: [String], cwd: String) -> [String]? {
        guard let parsed = try? OptionParser.parse(arguments, spec: cloneSpec, program: "git clone"),
              (1...2).contains(parsed.positionals.count)
        else { return nil }
        if parsed.positionals.count == 2 { return [parsed.positionals[1]] }
        let repository = parsed.positionals[0]
        let bare = parsed.has("--bare", "--mirror")
        guard let name = cloneDirectoryName(
            repository, isBundle: isBundleFile(repository, cwd: cwd), bare: bare)
        else { return nil }
        return [name]
    }

    /// git's `git_url_basename` (dir.c): the directory `git clone <repo>`
    /// creates when none is given. `https://host/team/.ssh` gives `.ssh`,
    /// which is why this has to be exact rather than "the last path
    /// component". nil where git itself would refuse to guess.
    static func cloneDirectoryName(_ repository: String, isBundle: Bool, bare: Bool) -> String? {
        let chars = Array(repository)
        var start = 0
        var end = chars.count

        // Skip the scheme, then any user@ in the authority.
        if let range = repository.range(of: "://") {
            start = repository.distance(from: repository.startIndex, to: range.upperBound)
        }
        var cursor = start
        while cursor < end, chars[cursor] != "/" {
            if chars[cursor] == "@" { start = cursor + 1 }
            cursor += 1
        }

        // Trailing slashes and whitespace, then a trailing "/.git".
        while start < end, chars[end - 1] == "/" || chars[end - 1].isWhitespace { end -= 1 }
        if end - start > 5, chars[end - 5] == "/", String(chars[(end - 4)..<end]) == ".git" {
            end -= 5
            while start < end, chars[end - 1] == "/" { end -= 1 }
        }

        // Only a host (a colon, no slash): drop a trailing :port.
        let span = chars[start..<end]
        if !span.contains("/"), span.contains(":") {
            var digits = end
            while start < digits, chars[digits - 1].isASCII, chars[digits - 1].isNumber { digits -= 1 }
            if start < digits, chars[digits - 1] == ":" { end = digits - 1 }
        }

        // Last component; ':' separates too (`host:repo.git`).
        var componentStart = end
        while start < componentStart, chars[componentStart - 1] != "/", chars[componentStart - 1] != ":" {
            componentStart -= 1
        }
        var name = String(chars[componentStart..<end])
        let suffix = isBundle ? ".bundle" : ".git"
        if name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        guard !name.isEmpty, name != "/" else { return nil }
        if bare { name += ".git" }

        // Runs of control characters and (ASCII) whitespace become one
        // space; leading and trailing ones go.
        var cleaned = ""
        var pendingSpace = false
        for char in name {
            let isBlank = char.unicodeScalars.allSatisfy { $0.value < 0x20 || $0 == " " }
            if isBlank {
                pendingSpace = true
                continue
            }
            if pendingSpace, !cleaned.isEmpty { cleaned.append(" ") }
            pendingSpace = false
            cleaned.append(char)
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    /// git treats a local repository argument that names a file (or
    /// `<arg>.bundle`) as a bundle, which changes the suffix it strips.
    private static func isBundleFile(_ repository: String, cwd: String) -> Bool {
        guard !repository.contains("://") else { return false }
        let base = repository.hasPrefix("/") ? repository : cwd + "/" + repository
        for candidate in [base, base + ".bundle"] {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory) {
                return !isDirectory.boolValue
            }
        }
        return false
    }
}
