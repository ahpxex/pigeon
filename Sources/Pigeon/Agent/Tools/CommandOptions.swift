import Foundation

/// Option tokenizer shared by the per-binary argv policies.
///
/// Policies here are allowlists, not denylists: git and curl accept
/// unique-prefix abbreviations of long options (`git grep
/// --open-files-i=…` is `--open-files-in-pager`), and short options
/// cluster (`curl -sSo out`), so "reject these flag strings" can never
/// be complete. Instead every option token must match a name the policy
/// knows, exactly; anything else — abbreviations included — is rejected.
struct OptionSpec {
    /// Long option names (without the leading `--`) that take no value.
    var longFlags: Set<String> = []
    /// Long option names that take a value, either `--name=value` or as
    /// the next token.
    var longValued: Set<String> = []
    /// Long options whose value is optional and only ever attached
    /// (`--decorate`, `--decorate=short`).
    var longOptionalValue: Set<String> = []
    /// Short letters that take no value; these may cluster (`-sSL`).
    var shortFlags: Set<Character> = []
    /// Short letters that take a value, attached (`-n5`, `-HAccept:x`) or
    /// as the next token. Must end a cluster.
    var shortValued: Set<Character> = []
    /// `-<digits>` is a valid token (git log -5).
    var allowsNumericShorthand = false
}

/// One parsed option occurrence.
struct ParsedOption {
    /// "--name" or "-x".
    var name: String
    var value: String?
}

struct OptionParseResult {
    var options: [ParsedOption] = []
    var positionals: [String] = []

    func has(_ names: String...) -> Bool {
        options.contains { names.contains($0.name) }
    }

    func values(of names: String...) -> [String] {
        options.filter { names.contains($0.name) }.compactMap(\.value)
    }
}

struct PolicyRejection: Error {
    var reason: String
}

enum OptionParser {
    /// Tokenize `args` against `spec`. Every token that starts with `-`
    /// must be a known option; a bare `--` ends options. Unknown options,
    /// abbreviations and malformed clusters throw.
    ///
    /// Tokens after `--` are positionals for the program, but they are
    /// still screened here: a value-taking option in front of `--` could
    /// make the program re-read what follows as options, so nothing that
    /// looks like an option is let through unexamined.
    static func parse(_ args: [String], spec: OptionSpec, program: String) throws -> OptionParseResult {
        var result = OptionParseResult()
        var index = 0
        var endOfOptions = false
        while index < args.count {
            let token = args[index]
            index += 1
            if endOfOptions {
                if token.hasPrefix("-"), token != "-" {
                    throw PolicyRejection(reason: "'\(token)' after -- looks like an option; not allowed for \(program)")
                }
                result.positionals.append(token)
                continue
            }
            if token == "--" {
                endOfOptions = true
                continue
            }
            if token == "-" || !token.hasPrefix("-") {
                result.positionals.append(token)
                continue
            }
            if token.hasPrefix("--") {
                let body = token.dropFirst(2)
                let name: String
                let attached: String?
                if let eq = body.firstIndex(of: "=") {
                    name = String(body[..<eq])
                    attached = String(body[body.index(after: eq)...])
                } else {
                    name = String(body)
                    attached = nil
                }
                if spec.longFlags.contains(name) {
                    guard attached == nil else {
                        throw PolicyRejection(reason: "'--\(name)' takes no value for \(program)")
                    }
                    result.options.append(.init(name: "--" + name, value: nil))
                } else if spec.longOptionalValue.contains(name) {
                    result.options.append(.init(name: "--" + name, value: attached))
                } else if spec.longValued.contains(name) {
                    if let attached {
                        result.options.append(.init(name: "--" + name, value: attached))
                    } else {
                        guard index < args.count else {
                            throw PolicyRejection(reason: "'--\(name)' needs a value")
                        }
                        result.options.append(.init(name: "--" + name, value: args[index]))
                        index += 1
                    }
                } else {
                    throw PolicyRejection(reason: "'--\(name)' is not an allowed option for \(program)")
                }
                continue
            }
            // Single dash: numeric shorthand or a short cluster.
            let letters = Array(token.dropFirst())
            if spec.allowsNumericShorthand, letters.allSatisfy(\.isNumber) {
                result.options.append(.init(name: "-n", value: String(letters)))
                continue
            }
            var position = 0
            while position < letters.count {
                let letter = letters[position]
                position += 1
                if spec.shortFlags.contains(letter) {
                    result.options.append(.init(name: "-\(letter)", value: nil))
                } else if spec.shortValued.contains(letter) {
                    if position < letters.count {
                        result.options.append(.init(name: "-\(letter)", value: String(letters[position...])))
                    } else {
                        guard index < args.count else {
                            throw PolicyRejection(reason: "'-\(letter)' needs a value")
                        }
                        result.options.append(.init(name: "-\(letter)", value: args[index]))
                        index += 1
                    }
                    position = letters.count
                } else {
                    throw PolicyRejection(reason: "'-\(letter)' (in '\(token)') is not an allowed option for \(program)")
                }
            }
        }
        return result
    }
}
