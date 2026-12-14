import Foundation
import PigeonLink
import PigeonText

/// Edits as the phone shows them, whichever agent made them: hunks of
/// " ", "+" and "-" lines, at most `lineLimit` lines in all — the rest
/// counted, never sent.
enum TranscriptDiff {
    typealias Raw = (old: Int, new: Int, lines: [String])

    static let lineLimit = 200

    static func capped(_ hunks: [Raw]) -> [Link.Agent.Hunk] {
        var budget = lineLimit
        var out: [Link.Agent.Hunk] = []
        for hunk in hunks {
            guard budget > 0 else {
                out[out.count - 1].omitted += hunk.lines.count
                continue
            }
            // Not `TranscriptText.line`: a diff line's leading space and
            // indentation matter.
            let kept = hunk.lines.prefix(budget).map { TranscriptText.cut(VisibleText.visible($0), limit: 400) }
            budget -= kept.count
            out.append(Link.Agent.Hunk(oldStart: hunk.old, newStart: hunk.new, lines: kept,
                                       omitted: hunk.lines.count - kept.count))
        }
        return out
    }

    /// A new file's content as one added hunk.
    static func added(_ content: String) -> [Raw] {
        var lines = content.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return [(0, 1, lines.map { "+" + $0 })]
    }

    /// A unified diff's hunks (file headers and "\ No newline" markers
    /// left out).
    static func unified(_ diff: String) -> [Raw] {
        var hunks: [Raw] = []
        for line in diff.components(separatedBy: "\n") {
            if line.hasPrefix("@@") {
                hunks.append((number(after: "-", in: line), number(after: "+", in: line), []))
            } else if !hunks.isEmpty, let first = line.first, first == " " || first == "+" || first == "-" {
                hunks[hunks.count - 1].lines.append(line)
            }
        }
        return hunks
    }

    /// The start line in "@@ -12,3 +12,4 @@" after `sign`.
    private static func number(after sign: Character, in header: String) -> Int {
        guard let start = header.dropFirst(2).firstIndex(of: sign) else { return 0 }
        return Int(header[header.index(after: start)...].prefix { $0.isNumber }) ?? 0
    }
}
