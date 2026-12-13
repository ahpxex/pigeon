import Foundation

/// A frame rewrapped to another width (the phone's), and where each of its
/// rows came from.
public struct ReflowedFrame: Equatable, Sendable {
    /// The rewrapped frame: `cols` is the new width, `wraps` marks rows the
    /// rewrapping (or the original line) continues past, `rowsAbove` and
    /// `rowsBelow` count rows that start in the source's overscan, and the
    /// cursor sits on the same character it was on.
    public var frame: ScreenFrame
    /// Per row of `frame`: the source row its first cell came from.
    public var sources: [Int]
}

extension ScreenFrame {
    /// Rewraps the captured rows to `columns`, the way a terminal of that
    /// width would have laid out the same lines: rows the source joined
    /// with soft wraps become one line again, trailing blanks of a line go
    /// (up to the cursor), and each line wraps at the new width. A wide
    /// character never splits: when it doesn't fit, a spacer ends the row
    /// and it starts the next one (as the VT core does).
    ///
    /// Only the primary screen's content is meant to be reflowed; lines
    /// that programs broke themselves (a TUI laid out for the source
    /// width) stay broken where they were and wrap again here.
    ///
    /// If the first captured row continues a line from above, that line's
    /// start is missing: it is rewrapped from where the capture begins.
    public func reflowed(toColumns columns: Int) -> ReflowedFrame {
        let width = max(2, columns)
        var rowsOut: [[Cell]] = []
        var wrapsOut: [Bool] = []
        var sources: [Int] = []
        var cursorOut: Cursor?

        var y = 0
        while y < rows.count {
            // One line: rows joined by soft wraps.
            var line: [Cell] = []
            var origin: [Int] = []          // source row of each cell
            var cursorIndex: Int?
            var end = y
            while true {
                let row = rows[end]
                let last = end == rows.count - 1 || !(end < wraps.count && wraps[end])
                var limit = row.count
                if !last {
                    // A spacer at a soft wrap held the place of a wide
                    // character that went to the next row.
                    if limit > 0, row[limit - 1].width == 0, !(limit >= 2 && row[limit - 2].width == 2) {
                        limit -= 1
                    }
                } else {
                    while limit > 0, row[limit - 1].isTrailingBlank { limit -= 1 }
                }
                if let cursor, cursor.y == end {
                    if last { limit = max(limit, min(row.count, cursor.x + 1)) }
                    cursorIndex = line.count + min(cursor.x, limit)
                }
                line.append(contentsOf: row.prefix(limit))
                origin.append(contentsOf: repeatElement(end, count: limit))
                if last { break }
                end += 1
            }

            // Wrap it.
            var current: [Cell] = []
            var currentSource = origin.first ?? y
            func emit(wrapping: Bool) {
                while current.count < width { current.append(.blank) }
                rowsOut.append(current)
                wrapsOut.append(wrapping)
                sources.append(currentSource)
                current = []
            }
            var index = 0
            while index < line.count {
                var cell = line[index]
                var span = 1
                if cell.width == 2 {
                    span = index + 1 < line.count && line[index + 1].width == 0 ? 2 : 1
                } else if cell.width == 0 {
                    // A spacer without its wide character (cut off at the
                    // capture's edge): keep its background as a blank.
                    cell.width = 1
                    cell.text = ""
                }
                let needed = cell.width == 2 ? 2 : 1
                if current.count + needed > width {
                    if current.count < width { current.append(Self.wrapSpacer) }
                    emit(wrapping: true)
                    currentSource = origin[index]
                }
                if current.isEmpty { currentSource = origin[index] }
                if let cursorIndex, cursorIndex >= index, cursorIndex < index + span, let cursor {
                    cursorOut = Cursor(x: current.count + (cursorIndex - index), y: rowsOut.count,
                                       style: cursor.style, blinking: cursor.blinking,
                                       wideTail: cursorIndex > index)
                }
                current.append(cell)
                if span == 2 {
                    current.append(line[index + 1])
                } else if cell.width == 2 {
                    current.append(Cell(text: "", width: 0, foreground: cell.foreground,
                                        background: cell.background, attributes: cell.attributes,
                                        underline: cell.underline, underlineColor: cell.underlineColor))
                }
                index += span
            }
            if let cursorIndex, cursorIndex >= line.count, let cursor {
                // Past the line's end (on a spacer that went away).
                if current.count >= width { emit(wrapping: true); currentSource = end }
                cursorOut = Cursor(x: current.count, y: rowsOut.count, style: cursor.style,
                                   blinking: cursor.blinking, wideTail: false)
            }
            emit(wrapping: false)
            y = end + 1
        }

        var frame = self
        frame.cols = width
        frame.rows = rowsOut
        frame.wraps = wrapsOut
        frame.rowsAbove = sources.prefix { $0 < rowsAbove }.count
        frame.rowsBelow = sources.reversed().prefix { $0 >= rows.count - rowsBelow }.count
        frame.cursor = cursorOut
        return ReflowedFrame(frame: frame, sources: sources)
    }

    /// Ends a row where a wide character didn't fit.
    static let wrapSpacer = Cell(text: "", width: 0, foreground: nil, background: nil,
                                 attributes: [], underline: .none, underlineColor: nil)

    /// The lines the rows hold: rows joined where they soft-wrap, spacers
    /// at wrap points dropped, trailing blanks trimmed. Reflowing to any
    /// width keeps these the same.
    public var logicalLines: [String] {
        var lines: [String] = []
        var line = ""
        for (y, row) in rows.enumerated() {
            let continues = y < wraps.count && wraps[y] && y < rows.count - 1
            var limit = row.count
            if continues, limit > 0, row[limit - 1].width == 0, !(limit >= 2 && row[limit - 2].width == 2) {
                limit -= 1
            }
            for cell in row.prefix(limit) where cell.width != 0 {
                line += cell.text.isEmpty ? " " : cell.text
            }
            if !continues {
                while line.last == " " { line.removeLast() }
                lines.append(line)
                line = ""
            }
        }
        return lines
    }
}

extension ScreenFrame.Cell {
    /// Nothing to see: no text and nothing that paints the cell.
    var isTrailingBlank: Bool {
        text.isEmpty && background == nil && underline == .none
            && !attributes.contains(.inverse) && !attributes.contains(.strikethrough)
            && !attributes.contains(.overline)
    }
}
