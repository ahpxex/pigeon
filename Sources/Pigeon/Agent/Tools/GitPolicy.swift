import Foundation

/// What the agent may do with git, decided from the argv alone.
///
/// Three layers:
/// - **Global options** before the subcommand are refused outright
///   (except a few harmless ones). `-C <dir>`, `--git-dir`,
///   `--namespace <x>` and friends take a separate value, so "the first
///   non-dash token" is not the subcommand — `git --namespace log clean
///   -fdx` runs `clean`. Refusing them makes `argv[1]` the subcommand.
/// - **Read-only subcommands** go through exact option allowlists
///   (`CommandOptions`). Several of them have write or exec modes
///   (`config` writes, `grep -O` runs a pager, `diff --output` writes a
///   file, `branch`/`tag`/`remote` mutate with positionals), so the
///   allowlists only admit the listing/reading forms.
/// - **Mutating subcommands** refuse options that execute programs
///   (abbreviation-aware), and `confirmationReason` names the calls that
///   cannot be undone or leave this machine.
///
/// Every git the agent runs also gets `hardeningEnvironment`: hooks off,
/// fsmonitor off, no pager, no prompts, no implicit bare repositories.
/// Hooks matter even for "safe" subcommands — `write_file
/// .git/hooks/pre-commit` + `chmod +x` + `git commit` would otherwise be
/// code execution with no confirmation. Bare repositories matter because
/// a git directory's `config` can name programs (core.sshCommand,
/// remote.*.uploadpack, …): inside `.git/` it is a hidden path and
/// writing it asks first, but `HEAD` + `config` + `objects/` + `refs/`
/// written at visible paths make the working directory itself a bare
/// repository that git would otherwise discover and obey.
enum GitPolicy {
    struct Invocation {
        var subcommand: String
        var arguments: [String]
    }

    /// Accepted before the subcommand; none takes a value.
    private static let harmlessGlobals: Set<String> = [
        "--no-pager", "-P", "--no-optional-locks", "--literal-pathspecs",
        "--no-replace-objects",
    ]

    /// Split `git <globals> <subcommand> <args>` (argv without "git").
    static func invocation(_ argv: [String]) throws -> Invocation {
        var index = 0
        while index < argv.count, argv[index].hasPrefix("-") {
            guard harmlessGlobals.contains(argv[index]) else {
                throw PolicyRejection(reason:
                    "git global option '\(argv[index])' is not allowed; put options after the subcommand "
                    + "(the command already runs in the working directory)")
            }
            index += 1
        }
        guard index < argv.count else {
            throw PolicyRejection(reason: "git needs a subcommand")
        }
        return Invocation(
            subcommand: argv[index],
            arguments: Array(argv[(index + 1)...]))
    }

    // MARK: Hardening

    /// Config forced onto every agent git run via GIT_CONFIG_COUNT (git
    /// ≥ 2.31), which outranks repository and global config and counts
    /// as protected (command-line) config — safe.bareRepository is only
    /// honored from protected config.
    private static let forcedConfig: [(String, String)] = [
        ("core.hooksPath", "/dev/null"),
        ("core.fsmonitor", "false"),
        ("core.pager", "cat"),
        ("safe.bareRepository", "explicit"),
    ]

    static var hardeningEnvironment: [String: String] {
        var env: [String: String] = [
            "GIT_PAGER": "cat",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_CONFIG_COUNT": String(forcedConfig.count),
        ]
        for (index, (key, value)) in forcedConfig.enumerated() {
            env["GIT_CONFIG_KEY_\(index)"] = key
            env["GIT_CONFIG_VALUE_\(index)"] = value
        }
        return env
    }

    /// Arguments inserted right after the subcommand. External diff
    /// drivers and textconv filters are commands configured per
    /// repository; a read must never run them.
    static func injectedArguments(for subcommand: String) -> [String] {
        switch subcommand {
        case "diff", "log", "show": return ["--no-ext-diff", "--no-textconv"]
        case "blame": return ["--no-textconv"]
        default: return []
        }
    }

    // MARK: Read-only

    static let readOnlySubcommands: Set<String> = [
        "log", "status", "diff", "show", "branch", "remote", "rev-parse",
        "describe", "ls-files", "blame", "tag", "shortlog", "config",
        "cat-file", "count-objects", "grep", "ls-remote",
    ]

    static func validateReadOnly(_ invocation: Invocation) throws {
        let sub = invocation.subcommand
        let args = invocation.arguments
        guard readOnlySubcommands.contains(sub) else {
            throw PolicyRejection(reason: "git \(sub) is not a read-only subcommand")
        }
        let program = "git \(sub)"
        switch sub {
        case "log", "show", "diff":
            _ = try OptionParser.parse(args, spec: revisionSpec, program: program)
        case "shortlog":
            _ = try OptionParser.parse(args, spec: shortlogSpec, program: program)
        case "status":
            _ = try OptionParser.parse(args, spec: statusSpec, program: program)
        case "grep":
            _ = try OptionParser.parse(args, spec: grepSpec, program: program)
        case "blame":
            _ = try OptionParser.parse(args, spec: blameSpec, program: program)
        case "describe":
            _ = try OptionParser.parse(args, spec: describeSpec, program: program)
        case "rev-parse":
            _ = try OptionParser.parse(args, spec: revParseSpec, program: program)
        case "ls-files":
            _ = try OptionParser.parse(args, spec: lsFilesSpec, program: program)
        case "cat-file":
            _ = try OptionParser.parse(args, spec: OptionSpec(shortFlags: ["t", "s", "e", "p"]), program: program)
        case "count-objects":
            _ = try OptionParser.parse(args, spec: OptionSpec(
                longFlags: ["verbose", "human-readable"], shortFlags: ["v", "H"]), program: program)
        case "ls-remote":
            _ = try OptionParser.parse(args, spec: lsRemoteSpec, program: program)
        case "branch":
            let parsed = try OptionParser.parse(args, spec: branchListSpec, program: program)
            if !parsed.positionals.isEmpty, !parsed.has("--list", "-l") {
                throw PolicyRejection(reason: "git branch with a name creates a branch; only listing is read-only (use --list <pattern>)")
            }
        case "tag":
            let parsed = try OptionParser.parse(args, spec: tagListSpec, program: program)
            if !parsed.positionals.isEmpty, !parsed.has("--list", "-l") {
                throw PolicyRejection(reason: "git tag with a name creates a tag; only listing is read-only (use --list <pattern>)")
            }
        case "remote":
            try validateRemoteRead(args)
        case "config":
            try validateConfigRead(args)
        default:
            throw PolicyRejection(reason: "git \(sub) is not a read-only subcommand")
        }
    }

    private static func validateRemoteRead(_ args: [String]) throws {
        let positionals = args.filter { !$0.hasPrefix("-") }
        let options = args.filter { $0.hasPrefix("-") }
        switch positionals.first {
        case nil:
            guard options.allSatisfy({ $0 == "-v" || $0 == "--verbose" }) else {
                throw PolicyRejection(reason: "git remote: only -v is allowed when listing")
            }
        case "show":
            guard options.allSatisfy({ $0 == "-n" }) else {
                throw PolicyRejection(reason: "git remote show: only -n is allowed")
            }
        case "get-url":
            guard options.allSatisfy({ $0 == "--push" || $0 == "--all" }),
                  positionals.count == 2
            else {
                throw PolicyRejection(reason: "git remote get-url takes one remote name (and optionally --push/--all)")
            }
        default:
            throw PolicyRejection(reason: "git remote \(positionals[0]) changes remotes; only listing, show and get-url are read-only")
        }
    }

    private static func validateConfigRead(_ args: [String]) throws {
        let parsed = try OptionParser.parse(args, spec: configReadSpec, program: "git config")
        // git ≥ 2.46 subcommand syntax: `git config get <name>` / `list`.
        switch parsed.positionals.first {
        case "get":
            guard parsed.positionals.count == 2 else {
                throw PolicyRejection(reason: "git config get takes exactly one key")
            }
            return
        case "list":
            guard parsed.positionals.count == 1 else {
                throw PolicyRejection(reason: "git config list takes no key")
            }
            return
        default:
            break
        }
        if parsed.has("--list", "-l") {
            guard parsed.positionals.isEmpty else {
                throw PolicyRejection(reason: "git config --list takes no key")
            }
            return
        }
        if parsed.has("--get", "--get-all", "--get-regexp") {
            guard (1...2).contains(parsed.positionals.count) else {
                throw PolicyRejection(reason: "git config --get takes a key (and optionally a value pattern)")
            }
            return
        }
        if parsed.has("--get-urlmatch") {
            guard parsed.positionals.count == 2 else {
                throw PolicyRejection(reason: "git config --get-urlmatch takes a key and a URL")
            }
            return
        }
        throw PolicyRejection(reason: "git config without --get/--list (or get/list) writes config; only reading is allowed")
    }

    // MARK: Read-only option tables

    private static let revisionSpec = OptionSpec(
        longFlags: [
            "oneline", "graph", "no-decorate", "shortstat", "numstat", "name-only",
            "name-status", "summary", "patch", "no-patch", "abbrev-commit",
            "no-abbrev-commit", "all", "branches", "tags", "remotes",
            "invert-grep", "regexp-ignore-case", "reverse", "first-parent",
            "merges", "no-merges", "follow", "relative-date", "cached", "staged",
            "color-words", "ignore-all-space", "ignore-space-change",
            "ignore-blank-lines", "ignore-space-at-eol", "function-context",
            "minimal", "patience", "histogram", "no-renames", "full-history",
            "simplify-merges", "simplify-by-decoration", "topo-order",
            "date-order", "author-date-order", "left-right", "cherry-pick",
            "cherry-mark", "boundary", "source", "use-mailmap", "no-mailmap",
            "exit-code", "quiet", "raw", "check", "compact-summary",
            "full-index", "binary", "text", "no-color", "no-ext-diff",
            "no-textconv", "cc", "no-prefix", "no-index", "merge-base",
            "all-match", "walk-reflogs", "parents", "children", "dense",
            "sparse", "ancestry-path", "show-pulls", "patch-with-stat",
            "patch-with-raw", "no-expand-tabs", "log-size", "pickaxe-all",
            "pickaxe-regex", "no-walk", "do-walk", "reflog", "ignore-missing",
            "remerge-diff",
        ],
        longValued: [
            "format", "pretty", "since", "until", "after", "before", "author",
            "committer", "grep", "max-count", "skip", "date", "diff-filter",
            "unified", "encoding", "line-prefix", "src-prefix", "dst-prefix",
            "inter-hunk-context", "stat-width", "stat-name-width",
            "stat-count", "stat-graph-width", "diff-merges", "diff-algorithm",
            "exclude", "glob", "decorate-refs", "decorate-refs-exclude",
            "max-parents", "min-parents", "since-as-filter", "grep-reflog",
        ],
        longOptionalValue: [
            "decorate", "abbrev", "color", "word-diff", "stat", "find-renames",
            "find-copies", "dirstat", "relative", "submodule",
            "ignore-submodules", "expand-tabs",
        ],
        shortFlags: [
            "p", "u", "s", "w", "b", "W", "M", "C", "c", "m", "q", "a", "z",
            "t", "r", "i", "R",
        ],
        shortValued: ["n", "U", "S", "G", "L"],
        allowsNumericShorthand: true)

    private static let shortlogSpec = OptionSpec(
        longFlags: [
            "summary", "numbered", "email", "committer", "all", "branches",
            "tags", "remotes", "no-merges", "merges",
        ],
        longValued: ["since", "until", "after", "before", "author", "group", "format"],
        shortFlags: ["s", "n", "e", "c"],
        allowsNumericShorthand: true)

    private static let statusSpec = OptionSpec(
        longFlags: [
            "short", "branch", "show-stash", "long", "verbose", "null",
            "no-column", "ahead-behind", "no-ahead-behind", "renames",
            "no-renames",
        ],
        longOptionalValue: [
            "porcelain", "untracked-files", "ignored", "ignore-submodules",
            "column", "find-renames",
        ],
        shortFlags: ["s", "b", "v", "z", "u"])

    private static let grepSpec = OptionSpec(
        longFlags: [
            "cached", "untracked", "no-index", "no-exclude-standard",
            "exclude-standard", "recurse-submodules", "text", "ignore-case",
            "word-regexp", "invert-match", "line-number", "column",
            "files-with-matches", "name-only", "files-without-match", "count",
            "full-name", "extended-regexp", "basic-regexp", "fixed-strings",
            "perl-regexp", "and", "or", "not", "only-matching", "quiet",
            "heading", "break", "show-function", "function-context", "null",
            "all-match", "no-recursive", "recursive", "no-color",
        ],
        longValued: [
            "max-depth", "context", "after-context", "before-context",
            "threads", "max-count",
        ],
        longOptionalValue: ["color"],
        shortFlags: [
            "i", "I", "w", "v", "n", "l", "L", "c", "h", "H", "E", "G", "F",
            "P", "o", "q", "r", "p", "W", "z", "a",
        ],
        shortValued: ["e", "A", "B", "C", "m"])

    private static let blameSpec = OptionSpec(
        longFlags: [
            "root", "show-stats", "porcelain", "line-porcelain", "incremental",
            "show-name", "show-number", "show-email", "minimal", "no-textconv",
            "color-lines", "color-by-age", "reverse", "first-parent",
        ],
        longValued: ["since", "date", "ignore-rev", "ignore-revs-file", "encoding"],
        longOptionalValue: ["abbrev"],
        shortFlags: ["b", "l", "t", "s", "n", "f", "e", "w", "c", "p", "M", "C"],
        shortValued: ["L"])

    private static let describeSpec = OptionSpec(
        longFlags: ["all", "tags", "contains", "long", "always", "first-parent", "exact-match"],
        longValued: ["match", "exclude", "candidates"],
        longOptionalValue: ["dirty", "broken", "abbrev"])

    private static let revParseSpec = OptionSpec(
        longFlags: [
            "show-toplevel", "git-dir", "absolute-git-dir", "git-common-dir",
            "show-prefix", "show-cdup", "verify", "quiet",
            "is-inside-work-tree", "is-inside-git-dir", "is-bare-repository",
            "is-shallow-repository", "symbolic", "symbolic-full-name", "all",
            "branches", "tags", "remotes", "local-env-vars",
            "show-superproject-working-tree", "shared-index-path", "sq",
            "revs-only", "no-revs", "flags", "no-flags",
        ],
        longValued: ["default", "since", "until", "after", "before", "path-format", "git-path"],
        longOptionalValue: ["short", "abbrev-ref", "show-object-format"],
        shortFlags: ["q"])

    private static let lsFilesSpec = OptionSpec(
        longFlags: [
            "cached", "deleted", "modified", "others", "ignored", "stage",
            "unmerged", "killed", "directory", "no-empty-directory",
            "exclude-standard", "full-name", "error-unmatch", "eol",
            "deduplicate", "debug", "recurse-submodules", "sparse",
        ],
        longValued: ["format", "exclude"],
        longOptionalValue: ["abbrev"],
        shortFlags: ["c", "d", "m", "o", "i", "s", "u", "k", "z", "t", "v", "f"])

    private static let lsRemoteSpec = OptionSpec(
        longFlags: ["heads", "tags", "refs", "branches", "quiet", "exit-code", "get-url", "symref"],
        longValued: ["sort"],
        shortFlags: ["h", "t", "b", "q"])

    private static let branchListSpec = OptionSpec(
        longFlags: [
            "all", "remotes", "verbose", "list", "show-current", "ignore-case",
            "no-color", "no-column", "no-abbrev", "omit-empty",
        ],
        longValued: ["contains", "no-contains", "merged", "no-merged", "points-at", "sort", "format"],
        longOptionalValue: ["color", "column", "abbrev"],
        shortFlags: ["a", "r", "v", "l", "i"])

    private static let tagListSpec = OptionSpec(
        longFlags: ["list", "ignore-case", "no-column", "omit-empty"],
        longValued: ["contains", "no-contains", "merged", "no-merged", "points-at", "sort", "format"],
        longOptionalValue: ["color", "column"],
        shortFlags: ["l", "i", "n"])

    private static let configReadSpec = OptionSpec(
        longFlags: [
            "get", "get-all", "get-regexp", "get-urlmatch", "list", "global",
            "system", "local", "worktree", "show-origin", "show-scope",
            "name-only", "null", "includes", "no-includes", "all", "regexp",
            "bool", "int", "bool-or-int", "path", "expiry-date",
        ],
        longValued: ["type", "default", "url"],
        shortFlags: ["l", "z"])

    // MARK: Mutating

    static let mutatingSubcommands: Set<String> = [
        "add", "commit", "restore", "switch", "checkout", "mv", "rm",
        "stash", "tag", "branch", "reset", "clean",
        "fetch", "pull", "push", "clone",
    ]

    /// Long options (per subcommand) that make git run a program or plant
    /// config that will. Matched abbreviation-aware: git accepts any
    /// unique prefix, so a token is refused when its name is a prefix of
    /// one of these.
    private static let execLongOptions: [String: [String]] = [
        "clone": ["upload-pack", "config", "template"],
        "fetch": ["upload-pack"],
        "pull": ["upload-pack"],
        "push": ["receive-pack", "exec"],
    ]

    /// Short letters with the same effect (`clone -u <cmd>`, `-c k=v`),
    /// refused anywhere in a cluster.
    private static let execShortOptions: [String: Set<Character>] = [
        "clone": ["u", "c"],
    ]

    static func validateMutating(_ invocation: Invocation) throws {
        let sub = invocation.subcommand
        guard mutatingSubcommands.contains(sub) else {
            throw PolicyRejection(reason: "git \(sub) is not an allowed mutating subcommand")
        }
        let longs = execLongOptions[sub] ?? []
        let shorts = execShortOptions[sub] ?? []
        for token in invocation.arguments {
            if token == "--" { break }
            if token.hasPrefix("--") {
                let name = token.dropFirst(2).split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
                if !name.isEmpty, let hit = longs.first(where: { $0.hasPrefix(name) }) {
                    throw PolicyRejection(reason: "git \(sub) --\(hit) can run arbitrary programs; not allowed")
                }
            } else if token.hasPrefix("-"), let letter = token.dropFirst().first(where: shorts.contains) {
                throw PolicyRejection(reason: "git \(sub) -\(letter) can run arbitrary programs; not allowed")
            }
        }
        if sub == "clone" { try validateClone(invocation.arguments) }
    }

    /// Why this mutating call needs the user's yes, or nil when it can be
    /// undone (reflog, index, a later commit) and stays on this machine.
    static func confirmationReason(_ invocation: Invocation, cwd: String) -> String? {
        let args = invocation.arguments
        let flags = ShortFlagView(args)
        switch invocation.subcommand {
        case "push":
            return "publishes to a remote"
        case "clean":
            return "permanently deletes untracked files"
        case "reset":
            if flags.has(long: "hard", "merge", "keep") {
                return "discards uncommitted changes"
            }
        case "restore":
            let staged = flags.has(long: "staged") || flags.has(short: "S")
            let worktree = flags.has(long: "worktree") || flags.has(short: "W")
            if !staged || worktree {
                return "discards uncommitted changes in the working tree"
            }
        case "checkout":
            return checkoutReason(args, flags: flags, cwd: cwd)
        case "switch":
            if flags.has(long: "discard-changes", "force") || flags.has(short: "f") {
                return "discards uncommitted changes"
            }
        case "stash":
            if let action = args.first(where: { !$0.hasPrefix("-") }), ["drop", "clear"].contains(action) {
                return "permanently deletes stashed changes"
            }
        case "branch":
            if flags.has(short: "D") || flags.has(short: "M") || flags.has(short: "C")
                || (flags.has(long: "delete") || flags.has(short: "d")) && (flags.has(long: "force") || flags.has(short: "f")) {
                return "deletes or overwrites a branch, possibly losing unmerged commits"
            }
        case "tag":
            if flags.has(long: "delete", "force") || flags.has(short: "d") || flags.has(short: "f") {
                return "deletes or replaces a tag (tags have no reflog)"
            }
        case "rm":
            if flags.has(long: "force") || flags.has(short: "f") {
                return "deletes files including uncommitted changes"
            }
        case "mv":
            if flags.has(long: "force") || flags.has(short: "f") {
                return "overwrites an existing file"
            }
        default:
            break
        }
        return nil
    }

    /// checkout is both "switch branch" (safe: uncommitted changes are
    /// carried or the switch refuses) and "restore paths" (discards
    /// changes). Without resolving revisions, treat it as a path restore
    /// whenever anything says so: --, ., forcing flags, more than one
    /// operand, or an operand that exists as a path.
    private static func checkoutReason(_ args: [String], flags: ShortFlagView, cwd: String) -> String? {
        if flags.has(long: "force", "ours", "theirs", "patch", "merge", "pathspec-from-file")
            || flags.has(short: "f")
            || flags.has(short: "p") || flags.has(short: "m") || args.contains("--") {
            return "overwrites files in the working tree, discarding uncommitted changes"
        }
        var operands: [String] = []
        var index = 0
        while index < args.count {
            let token = args[index]
            index += 1
            if ["-b", "-B", "--orphan"].contains(token) {
                index += 1  // the new branch name
                continue
            }
            if !token.hasPrefix("-") { operands.append(token) }
        }
        let names = operands
        if names.count > 1 || names.contains(".") {
            return "overwrites files in the working tree, discarding uncommitted changes"
        }
        if let only = names.first {
            let path = URL(fileURLWithPath: only, relativeTo: URL(fileURLWithPath: cwd)).path
            if FileManager.default.fileExists(atPath: path) {
                return "overwrites \(only) with the committed version, discarding uncommitted changes"
            }
        }
        return nil
    }
}

/// Option presence for confirmation checks: `--name`/`--name=…`, and
/// short letters anywhere in single-dash clusters (`-fd`). Stops at `--`.
///
/// Long names match the way git parses them: any non-empty prefix is
/// accepted (`--ha` is `--hard`). Over-matching here only ever asks for
/// a confirmation that wasn't needed; under-matching would skip one.
struct ShortFlagView {
    private var longs: Set<String> = []
    private var shorts: Set<Character> = []

    init(_ args: [String]) {
        for token in args {
            if token == "--" { break }
            if token.hasPrefix("--") {
                let name = token.dropFirst(2).split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
                longs.insert(name)
            } else if token.hasPrefix("-"), token.count > 1 {
                shorts.formUnion(token.dropFirst())
            }
        }
    }

    func has(long names: String...) -> Bool {
        longs.contains { token in
            !token.isEmpty && names.contains { $0.hasPrefix(token) }
        }
    }

    func has(short letter: Character) -> Bool {
        shorts.contains(letter)
    }
}
