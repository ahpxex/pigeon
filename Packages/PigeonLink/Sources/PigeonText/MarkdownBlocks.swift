import Foundation

/// Block structure of a Markdown document (a Claude Code plan), for
/// showing it as a document rather than as source. Inline markup
/// (emphasis, `code`, links) is left in the text for the view's
/// AttributedString to interpret. Nothing is dropped: a line this parser
/// doesn't recognize is part of a paragraph, and tables are shown as
/// written in a monospaced block.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    /// `marker` is "•" for bullets, or the item's own number ("3.").
    case listItem(depth: Int, marker: String, text: String)
    case code(String)
    case quote(String)
    case table(String)
    case paragraph(String)
    case rule

    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var table: [String] = []
        var code: [String]?
        var fence = ""

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "))) }
            if !table.isEmpty { blocks.append(.table(table.joined(separator: "\n"))) }
            paragraph = []; quote = []; table = []
        }

        for rawLine in markdown.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if var lines = code {
                if trimmed.hasPrefix(fence), trimmed.drop(while: { $0 == fence.first }).allSatisfy(\.isWhitespace) {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    code = nil
                } else {
                    lines.append(line)
                    code = lines
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                fence = String(trimmed.prefix { $0 == trimmed.first })
                code = []
                continue
            }
            if trimmed.isEmpty { flush(); continue }
            if let heading = Self.heading(trimmed) { flush(); blocks.append(heading); continue }
            if Self.isRule(trimmed) { flush(); blocks.append(.rule); continue }
            if trimmed.hasPrefix("|") {
                if table.isEmpty { flush() }
                table.append(trimmed)
                continue
            }
            if trimmed.hasPrefix(">") {
                if quote.isEmpty { flush() }
                quote.append(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
                continue
            }
            if let item = Self.listItem(line) { flush(); blocks.append(item); continue }
            if !quote.isEmpty || !table.isEmpty { flush() }
            // A continuation line of a list item joins the item.
            if paragraph.isEmpty, line.first == " ",
               case .listItem(let depth, let marker, let text)? = blocks.last {
                blocks[blocks.count - 1] = .listItem(depth: depth, marker: marker, text: text + " " + trimmed)
                continue
            }
            paragraph.append(trimmed)
        }
        // An unclosed fence still shows everything after it.
        if let code { blocks.append(.code(code.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    private static func heading(_ line: String) -> MarkdownBlock? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        // Closing hashes ("## Title ##") are decoration.
        while text.hasSuffix("#") { text.removeLast() }
        return .heading(level: hashes, text: text.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ line: String) -> Bool {
        let marks = line.filter { !$0.isWhitespace }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func listItem(_ line: String) -> MarkdownBlock? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
            .reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let body = line.drop { $0 == " " || $0 == "\t" }
        if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
            return .listItem(depth: indent / 2, marker: "•",
                             text: body.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        let digits = body.prefix { $0.isASCII && $0.isNumber }
        guard (1...9).contains(digits.count) else { return nil }
        let after = body.dropFirst(digits.count)
        guard let delimiter = after.first, delimiter == "." || delimiter == ")",
              after.dropFirst().first == " "
        else { return nil }
        return .listItem(depth: indent / 2, marker: "\(digits).",
                         text: after.dropFirst(2).trimmingCharacters(in: .whitespaces))
    }
}
