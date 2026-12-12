import Foundation

/// Per-binary argv rules for `run_command`, the read-only tool. A binary
/// without an entry here takes any arguments: nothing in its option set
/// writes files or runs programs (ls, cat, ps, dig, …).
enum ReadOnlyPolicies {
    /// Validate one stage and return the argv to actually exec (some
    /// binaries get safety arguments injected).
    static func prepare(_ argv: [String]) throws -> (arguments: [String], environment: [String: String]) {
        guard let binary = argv.first else { throw PolicyRejection(reason: "empty argv stage") }
        let args = Array(argv.dropFirst())
        switch binary {
        case "git":
            let invocation = try GitPolicy.invocation(args)
            try GitPolicy.validateReadOnly(invocation)
            return (
                [invocation.subcommand]
                    + GitPolicy.injectedArguments(for: invocation.subcommand)
                    + invocation.arguments,
                GitPolicy.hardeningEnvironment.merging(["GIT_OPTIONAL_LOCKS": "0"]) { $1 })
        case "curl":
            try validateCurl(args)
            // -q must come first: it stops curl from reading ~/.curlrc,
            // which could carry an output file. --proto keeps curl to
            // HTTP(S) — no file://, gopher:// or dict:// to local daemons,
            // including across redirects.
            return (["-q", "--proto", "=http,https", "--proto-redir", "=http,https"] + args, [:])
        case "find":
            try validateFind(args)
        case "tree":
            try rejectShortLetters(args, letters: ["o", "R"], program: "tree",
                                   why: "writes files")
        case "file":
            try rejectShortLetters(args, letters: ["C"], program: "file", why: "writes a compiled magic file")
            if args.contains(where: { $0.hasPrefix("--compile") }) {
                throw PolicyRejection(reason: "file --compile writes files")
            }
        case "codesign":
            try validateCodesign(args)
        default:
            break
        }
        return (args, [:])
    }

    // MARK: curl

    private static let curlSpec = OptionSpec(
        longFlags: [
            "silent", "show-error", "location", "include", "head", "verbose",
            "insecure", "compressed", "fail", "fail-with-body", "get",
            "no-buffer", "raw", "path-as-is", "http1.0", "http1.1", "http2",
            "http2-prior-knowledge", "ipv4", "ipv6", "no-keepalive",
            "no-progress-meter", "globoff", "tcp-nodelay", "location-trusted",
        ],
        longValued: [
            "request", "header", "data", "data-raw", "data-binary",
            "data-ascii", "data-urlencode", "json", "max-time",
            "connect-timeout", "user-agent", "referer", "user", "range",
            "proxy", "noproxy", "resolve", "connect-to", "retry",
            "retry-delay", "retry-max-time", "max-filesize", "limit-rate",
            "url", "cookie", "oauth2-bearer", "write-out", "max-redirs",
            "form", "form-string", "output",
        ],
        shortFlags: ["s", "S", "L", "i", "I", "v", "k", "f", "G", "N", "g", "4", "6", "0"],
        shortValued: ["X", "H", "d", "m", "A", "e", "u", "r", "x", "b", "w", "F", "o"])

    private static func validateCurl(_ args: [String]) throws {
        let parsed = try OptionParser.parse(args, spec: curlSpec, program: "curl")
        for option in parsed.options {
            guard let value = option.value else { continue }
            switch option.name {
            case "-d", "--data", "--data-binary", "--data-ascii", "--json", "-H", "--header":
                // A leading @ reads a local file and sends it.
                if value.hasPrefix("@") {
                    throw PolicyRejection(reason: "curl \(option.name) @file uploads a local file; not allowed")
                }
            case "--data-urlencode":
                // Forms: content, =content, name=content, @file, name@file.
                let at = value.firstIndex(of: "@")
                let eq = value.firstIndex(of: "=")
                if let at, eq.map({ at < $0 }) ?? true {
                    throw PolicyRejection(reason: "curl --data-urlencode name@file uploads a local file; not allowed")
                }
            case "-F", "--form":
                // `name=@file`, `name=<file`, and the `;headers=@file`
                // modifier all read local files; refuse @ and < anywhere
                // in the value part.
                if let eq = value.firstIndex(of: "="),
                   value[value.index(after: eq)...].contains(where: { $0 == "@" || $0 == "<" }) {
                    throw PolicyRejection(reason: "curl -F with @ or < reads local files; not allowed (use --form-string)")
                }
            case "-w", "--write-out":
                if value.hasPrefix("@") || value.contains("%output{") {
                    throw PolicyRejection(reason: "curl --write-out with @file or %output{} touches local files")
                }
            case "-b", "--cookie":
                // Without '=' the value is a cookie *file* to read.
                if !value.contains("=") {
                    throw PolicyRejection(reason: "curl -b <file> reads a local cookie file; pass name=value instead")
                }
            case "-o", "--output":
                // `-o /dev/null -w %{http_code}` is the everyday "what
                // status does this return"; any other target is a write.
                guard value == "/dev/null" else {
                    throw PolicyRejection(reason: "curl \(option.name) writes a local file; "
                        + "only \(option.name) /dev/null (discard the body) is allowed")
                }
            case "--url":
                try checkURLScheme(value)
            default:
                break
            }
        }
        for positional in parsed.positionals {
            try checkURLScheme(positional)
        }
    }

    private static func checkURLScheme(_ value: String) throws {
        guard let range = value.range(of: "://") else { return }
        let scheme = value[..<range.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else {
            throw PolicyRejection(reason: "curl is limited to http(s); '\(scheme)://' is not allowed")
        }
    }

    // MARK: find

    /// find primaries can't be abbreviated, so a prefix match is complete:
    /// -exec/-execdir/-ok/-okdir run programs, -delete deletes,
    /// -fprint/-fprint0/-fprintf/-fls write files.
    private static let findDangerousPrefixes = ["-exec", "-ok", "-delete", "-fprint", "-fls"]

    private static func validateFind(_ args: [String]) throws {
        if let bad = args.first(where: { arg in findDangerousPrefixes.contains { arg.hasPrefix($0) } }) {
            throw PolicyRejection(reason: "'\(bad)' is not allowed for find (runs programs, deletes or writes files)")
        }
    }

    // MARK: codesign

    private static let codesignSpec = OptionSpec(
        longFlags: ["display", "verify", "deep", "strict", "check-notarization", "xml"],
        longValued: ["entitlements"],
        longOptionalValue: ["verbose"],
        shortFlags: ["d", "v"],
        shortValued: ["r"])

    private static func validateCodesign(_ args: [String]) throws {
        let parsed = try OptionParser.parse(args, spec: codesignSpec, program: "codesign")
        guard parsed.has("-d", "--display", "-v", "--verify") else {
            throw PolicyRejection(reason: "codesign is limited to --display / --verify")
        }
        // In display mode these name an output; only stdout is allowed.
        for option in parsed.options where ["--entitlements", "-r"].contains(option.name) {
            guard option.value == "-" || option.value == ":-" else {
                throw PolicyRejection(reason: "codesign \(option.name) may only print to stdout (-)")
            }
        }
    }

    // MARK: Helpers

    private static func rejectShortLetters(
        _ args: [String], letters: Set<Character>, program: String, why: String
    ) throws {
        for token in args where token.hasPrefix("-") && !token.hasPrefix("--") {
            if let letter = token.dropFirst().first(where: letters.contains) {
                throw PolicyRejection(reason: "\(program) -\(letter) \(why); not allowed")
            }
        }
    }
}
