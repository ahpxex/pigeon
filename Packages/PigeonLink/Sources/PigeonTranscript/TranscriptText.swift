import Foundation
import PigeonLink
import PigeonText

/// How transcript text is made fit for the phone: the agent's prose stays
/// prose, terminal output loses its escape sequences, and anything that
/// names what ran has its invisible characters spelled out. Everything long
/// is cut here, on the Mac, and says how much was cut.
enum TranscriptText {
    /// The agent's and the user's words (Markdown, prompts, notices):
    /// newlines and tabs stay, other C0 controls, DEL and C1 go. Format
    /// characters stay — emoji sequences need ZWJ — since this text is
    /// read, not approved.
    static func prose(_ raw: String) -> String {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        guard text.unicodeScalars.contains(where: isControl) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !isControl(scalar) { out.append(scalar) }
        return String(out)
    }

    /// Text that names what ran — a command, a path, a pattern — on one
    /// line, with nothing in it invisible.
    static func line(_ raw: String, limit: Int = 500) -> String {
        cut(VisibleText.oneLine(raw), limit: limit)
    }

    /// Terminal output as the terminal would have left it: escape sequences
    /// (colour, cursor movement, OSC) removed, a line rewritten by `\r`
    /// (progress bars) showing what it ended as; whatever control or format
    /// characters remain are spelled out.
    static func output(_ raw: String) -> String {
        var stripped = String.UnicodeScalarView()
        var scalars = raw.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            switch scalar.value {
            case 0x1B:
                guard let next = scalars.next() else { break }
                if next == "[" {
                    skipCSI(&scalars)
                } else if next == "]" || next == "P" || next == "_" || next == "^" {
                    skipString(&scalars)
                }
                // Any other ESC sequence is ESC plus one character.
            case 0x9B: skipCSI(&scalars)
            case 0x9D, 0x90, 0x9F, 0x9E: skipString(&scalars)
            default: stripped.append(scalar)
            }
        }
        let lines = String(stripped).split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            line.lastIndex(of: "\r").map { line[line.index(after: $0)...] } ?? line
        }
        return VisibleText.visible(lines.joined(separator: "\n"))
    }

    /// `text`, or its first `head` and last `tail` characters with the
    /// count left out between them; cuts move to a line break when one is
    /// close.
    static func clip(_ text: String, head: Int, tail: Int) -> Link.Agent.Clipped {
        let count = text.count
        guard count > head + tail else { return Link.Agent.Clipped(head: text) }
        var front = text.prefix(head)
        if let newline = front.lastIndex(of: "\n"), front.distance(from: newline, to: front.endIndex) < head / 4 {
            front = front[..<newline]
        }
        var back = text.suffix(tail)
        if tail > 0, let newline = back.firstIndex(of: "\n"), back.distance(from: back.startIndex, to: newline) < tail / 4 {
            back = back[back.index(after: newline)...]
        }
        return Link.Agent.Clipped(head: String(front), tail: back.isEmpty ? nil : String(back),
                                  omitted: count - front.count - back.count)
    }

    /// `text` cut to `limit` characters, saying how many more there were.
    static func cut(_ text: String, limit: Int) -> String {
        let count = text.count
        guard count > limit else { return text }
        return String(text.prefix(limit)) + "… (\(count - limit) more characters)"
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if scalar == "\n" || scalar == "\t" { return false }
        return value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value)
    }

    /// Parameters and intermediates, up to and including the final byte.
    private static func skipCSI(_ scalars: inout String.UnicodeScalarView.Iterator) {
        while let scalar = scalars.next() {
            if (0x40...0x7E).contains(scalar.value) { return }
            if scalar.value < 0x20 || scalar.value > 0x7E { return }  // malformed: stop here
        }
    }

    /// OSC/DCS/APC/PM: up to BEL, ST (ESC \) or C1 ST.
    private static func skipString(_ scalars: inout String.UnicodeScalarView.Iterator) {
        while let scalar = scalars.next() {
            switch scalar.value {
            case 0x07, 0x9C: return
            case 0x1B: _ = scalars.next(); return
            default: continue
            }
        }
    }
}
