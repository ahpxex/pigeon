import Foundation

/// Reading and rewriting the coding agents' own config files (Claude Code
/// settings.json, Codex hooks.json and config.toml). These files belong to
/// the user, so the rules are conservative:
///
/// - A file Pigeon can't understand is never rewritten. Replacing an
///   unparsable settings.json with a hooks-only one would silently wipe
///   the user's permissions, env and model settings.
/// - A symlinked file (dotfiles managed by stow, chezmoi, a git repo…) is
///   updated at its target; the link itself stays.
/// - The file keeps its permission bits (settings.json is often 0600).
/// - A write that wouldn't change the bytes doesn't happen.
enum HookConfigFiles {
    enum Failure: LocalizedError {
        case unreadable(URL, String)
        case unexpectedShape(URL, String)
        case codexFeaturesInline(URL)

        var errorDescription: String? {
            switch self {
            case .unreadable(let url, let reason):
                return "\(displayPath(url)) \(reason), so Pigeon left it untouched. "
                    + "Fix the file and try again."
            case .unexpectedShape(let url, let reason):
                return "\(displayPath(url)): \(reason), so Pigeon left it untouched."
            case .codexFeaturesInline(let url):
                return "\(displayPath(url)) defines features as an inline table. "
                    + "Add hooks = true to it to use this."
            }
        }
    }

    static func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    // MARK: - JSON

    /// The file's top-level object, `[:]` for an empty file, nil when the
    /// file doesn't exist. Anything else (invalid JSON, JSON with
    /// comments, a top-level array) throws.
    static func readJSONObject(at url: URL) throws -> [String: Any]? {
        guard let data = try readIfPresent(url) else { return nil }
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw Failure.unreadable(url, "isn't valid JSON")
        }
        guard let root = object as? [String: Any] else {
            throw Failure.unexpectedShape(url, "the top level isn't a JSON object")
        }
        return root
    }

    static func writeJSONObject(_ root: [String: Any], to url: URL) throws {
        var data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        try write(data, to: url)
    }

    // MARK: - Files

    static func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw Failure.unreadable(url, "couldn't be read (\(error.localizedDescription))")
        }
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
        throw Failure.unreadable(url, "is a symlink loop")
    }

    // MARK: - Codex features.hooks (config.toml)

    enum CodexHooksFlag: Equatable {
        case enabled
        case disabled
        /// Present with a value that isn't a boolean; Codex reports it.
        case malformed
        case absent
    }

    /// The TOML edit that turns Codex hooks on: nil when the file already
    /// says something about `features.hooks` (true, or a malformed value
    /// Codex will complain about itself), the new text otherwise. Throws
    /// when the user set it to false (their choice stands) or when the
    /// flag can't be added without restructuring their file.
    static func enablingCodexHooks(in text: String, file: URL) throws -> String? {
        let scan = CodexFeatureScan(text)
        switch scan.flag {
        case .enabled, .malformed: return nil
        case .disabled: throw ActivityHooks.HookError.codexFeatureDisabled
        case .absent: break
        }
        if scan.inlineFeaturesTable { throw Failure.codexFeaturesInline(file) }

        // components(separatedBy:) splits on the "\n" code unit; Swift's
        // Character-based split would treat "\r\n" as one unsplittable unit.
        var lines = text.components(separatedBy: "\n")
        let eol = text.contains("\r\n") ? "\r\n" : "\n"
        func insert(_ line: String, after index: Int) {
            let cr = lines[index].hasSuffix("\r") ? "\r" : ""
            lines.insert(line + cr, at: index + 1)
        }
        if let header = scan.featuresHeaderLine {
            insert("hooks = true # added by Pigeon", after: header)
            return lines.joined(separator: "\n")
        }
        if let dotted = scan.rootDottedFeaturesLine {
            // `features.x = …` at the root already defines the table; a
            // `[features]` header after it would be a TOML redefinition.
            insert("features.hooks = true # added by Pigeon", after: dotted)
            return lines.joined(separator: "\n")
        }
        var result = text
        if !result.isEmpty {
            if result.utf8.last != UInt8(ascii: "\n") { result += eol }
            result += eol
        }
        return result + "[features]" + eol + "hooks = true # added by Pigeon" + eol
    }
}

/// A line scanner that understands just enough TOML to find
/// `features.hooks`: table headers, dotted keys, comments, and the string
/// and multi-line array forms that could otherwise make a value line look
/// like a header or key.
struct CodexFeatureScan {
    private(set) var flag: HookConfigFiles.CodexHooksFlag = .absent
    private(set) var featuresHeaderLine: Int?
    private(set) var rootDottedFeaturesLine: Int?
    private(set) var inlineFeaturesTable = false

    init(_ text: String) {
        var table: [String] = []
        var multilineString: String?  // closing delimiter while inside one
        var depth = 0  // open [ / { of a multi-line value

        for (index, rawLine) in text.components(separatedBy: "\n").enumerated() {
            var line = Substring(rawLine)
            if let closing = multilineString {
                guard let end = line.range(of: closing) else { continue }
                multilineString = nil
                line = line[end.upperBound...]
                if depth == 0 { continue }
            }
            let lexed = Self.lex(line)
            if depth > 0 {
                depth = max(0, depth + lexed.depthDelta)
                multilineString = lexed.opensMultiline
                continue
            }
            let code = lexed.code.trimmingCharacters(in: .whitespacesAndNewlines)
            multilineString = lexed.opensMultiline
            if code.isEmpty { continue }

            if code.hasPrefix("[") {
                let isArray = code.hasPrefix("[[")
                let inner = code.dropFirst(isArray ? 2 : 1)
                    .prefix { $0 != "]" }
                // An array-of-tables element is never the features table;
                // the marker keeps its keys from matching features.hooks.
                table = Self.keyPath(inner) + (isArray ? ["[]"] : [])
                if !isArray, table == ["features"], featuresHeaderLine == nil {
                    featuresHeaderLine = index
                }
                continue
            }
            guard let equals = Self.unquotedEquals(in: code) else { continue }
            let key = Self.keyPath(code[..<equals])
            let value = code[code.index(after: equals)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            depth = max(0, lexed.depthDelta)
            let path = table + key

            if path == ["features", "hooks"] {
                flag = Self.boolean(value)
            } else if table.isEmpty, key.first == "features" {
                if key.count > 1, rootDottedFeaturesLine == nil {
                    rootDottedFeaturesLine = index
                } else if key == ["features"], value.hasPrefix("{") {
                    inlineFeaturesTable = true
                    if let inline = Self.inlineHooks(value) { flag = inline }
                }
            }
        }
    }

    private static func boolean(_ value: String) -> HookConfigFiles.CodexHooksFlag {
        switch value {
        case "true": return .enabled
        case "false": return .disabled
        default: return .malformed
        }
    }

    /// `hooks = <bool>` inside a single-line inline table.
    private static func inlineHooks(_ value: String) -> HookConfigFiles.CodexHooksFlag? {
        let body = value.dropFirst().prefix { $0 != "}" }
        for pair in body.split(separator: ",") {
            guard let equals = unquotedEquals(in: pair) else { continue }
            if keyPath(pair[..<equals]) == ["hooks"] {
                return boolean(
                    pair[pair.index(after: equals)...]
                        .trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return nil
    }

    /// `a."b".c` → ["a", "b", "c"] (quotes stripped, whitespace trimmed).
    private static func keyPath<S: StringProtocol>(_ raw: S) -> [String] {
        raw.split(separator: ".", omittingEmptySubsequences: false).map { part in
            var key = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.count >= 2,
               let first = key.first, first == "\"" || first == "'",
               key.last == first
            {
                key = String(key.dropFirst().dropLast())
            }
            return key
        }
    }

    private static func unquotedEquals<S: StringProtocol>(in code: S) -> S.Index? {
        var quote: Character?
        var index = code.startIndex
        while index < code.endIndex {
            let c = code[index]
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "=" {
                return index
            }
            index = code.index(after: index)
        }
        return nil
    }

    private struct Lexed {
        var code: Substring
        var depthDelta = 0
        var opensMultiline: String?
    }

    /// Splits off a trailing comment and tracks brackets and strings so a
    /// `#`, `[` or `=` inside a string is never mistaken for syntax.
    private static func lex(_ line: Substring) -> Lexed {
        var result = Lexed(code: line)
        var index = line.startIndex
        while index < line.endIndex {
            let rest = line[index...]
            if let delimiter = ["\"\"\"", "'''"].first(where: { rest.hasPrefix($0) }) {
                let after = line.index(index, offsetBy: 3)
                guard let close = line[after...].range(of: delimiter) else {
                    result.code = line[..<index]
                    result.opensMultiline = delimiter
                    return result
                }
                index = close.upperBound
                continue
            }
            let c = line[index]
            switch c {
            case "#":
                result.code = line[..<index]
                return result
            case "\"", "'":
                var scan = line.index(after: index)
                while scan < line.endIndex, line[scan] != c {
                    if c == "\"", line[scan] == "\\" {
                        scan = line.index(after: scan)
                        if scan == line.endIndex { break }
                    }
                    scan = line.index(after: scan)
                }
                index = scan < line.endIndex ? line.index(after: scan) : scan
                continue
            case "[", "{":
                result.depthDelta += 1
            case "]", "}":
                result.depthDelta -= 1
            default:
                break
            }
            index = line.index(after: index)
        }
        return result
    }
}
