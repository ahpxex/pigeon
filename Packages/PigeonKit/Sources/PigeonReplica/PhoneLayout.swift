import Foundation

/// The phone's rewrapped view of the primary screen around one place in
/// it: a captured frame (the replica's viewport plus overscan) rewrapped
/// to the phone's width, starting at a line start and ending where the
/// content does, with where the viewport's top row landed and an
/// estimate for the scrollback outside the capture.
///
/// The place is the replica's own viewport: scrolled up, the VT core pins
/// it to its row while output arrives and while old scrollback is
/// pruned, so "the viewport's top row, then `sub` rewrapped rows down" is
/// an anchor that never needs fixing up. Following the output, the
/// viewport sits at the bottom and the view shows the end.
///
/// A line is rewrapped from its start: a capture that begins inside a
/// line drops the rows before the first line start, so the rows from the
/// anchor on come out the same wherever the capture begins (sliding the
/// capture never reflows what is on screen). Only a line longer than any
/// capture (one starting above the viewport by more than the caller will
/// capture) is rewrapped from where the capture begins; `startsMidLine`
/// says so.
public struct PhoneLayout: Equatable, Sendable {
    /// The rewrapped rows: `cols` is the phone's width, `rowsAbove` and
    /// `rowsBelow` are 0, `cursor` indexes `rows`. `scrollbar` is the
    /// source's.
    public private(set) var frame: ScreenFrame
    /// Per row of `frame`: the source row its first cell came from, in
    /// scrollback rows (the `scrollbar.offset` space).
    public private(set) var sources: [Int]
    /// The first row from the viewport's top source row (`rows.count`
    /// when the viewport's rows were all trimmed away as blank).
    public private(set) var anchor: Int
    /// When the capture reaches the end: the first row from the top row
    /// of the screen (the Mac's grid, scrolled to the bottom), or
    /// `rows.count` when the screen is all blank. A view following the
    /// output keeps this row on screen, as a terminal does: after `clear`
    /// the prompt is at the top, not under the output `clear` moved into
    /// the scrollback.
    public private(set) var screenTop: Int?
    /// Scrollback rows above the first row, and below the last captured
    /// one: outside this layout, so only estimated (`placement`).
    public private(set) var sourceRowsAbove: Int
    public private(set) var sourceRowsBelow: Int
    /// The capture began inside a line whose start it didn't reach, and
    /// the anchor is in that line: the rows above the next line start are
    /// rewrapped from the capture's first row.
    public private(set) var startsMidLine: Bool
    /// Rewrapped rows per source row in the capture (before trimming the
    /// blank end): the estimate for the scrollback outside it.
    public private(set) var ratio: Double

    /// Nothing below the last row: the capture reached the end of the
    /// screen (trailing blank rows below the cursor are left out).
    public var reachesEnd: Bool { sourceRowsBelow == 0 }
    /// Nothing above the first row.
    public var reachesTop: Bool { sourceRowsAbove == 0 }

    /// Source rows of the capture (in its own indexing), and where each
    /// line in it starts: what overscan requests are worked out from.
    private let sourceTop: Int
    private let sourceWraps: [Bool]
    private let viewportIndex: Int

    public init(_ source: ScreenFrame, columns: Int) {
        let reflowed = source.reflowed(toColumns: columns)
        let top = source.scrollbar.offset - source.rowsAbove
        sourceTop = top
        sourceWraps = source.wraps
        viewportIndex = source.rowsAbove

        // The first line that starts in the capture, if the anchor's line
        // isn't cut off.
        var start = 0
        var midLine = false
        if top > 0 {
            if let first = (1..<max(1, source.rows.count)).first(where: { !source.wraps[$0 - 1] }),
               first <= source.rowsAbove {
                start = first
            } else if source.rows.count > 1 {
                midLine = true
            }
        }
        let drop = reflowed.sources.firstIndex { $0 >= start } ?? reflowed.sources.count
        var rows = Array(reflowed.frame.rows[drop...])
        var wraps = Array(reflowed.frame.wraps[drop...])
        var sources = reflowed.sources[drop...].map { $0 + top }
        var cursor = reflowed.frame.cursor
        cursor?.y -= drop
        let keptSourceRows = source.rows.count - start
        ratio = keptSourceRows > 0 && !rows.isEmpty ? Double(rows.count) / Double(keptSourceRows) : 1

        // The end of the screen: the content ends at the cursor or the
        // last row with something on it, whichever is lower. (A fresh
        // prompt at the top of the Mac's grid is followed by rows that are
        // only blank.)
        let reachesEnd = top + source.rows.count >= source.scrollbar.total
        if reachesEnd {
            var last = rows.lastIndex { row in row.contains { !$0.isTrailingBlank } } ?? -1
            if let cursor { last = max(last, cursor.y) }
            rows.removeSubrange((last + 1)...)
            wraps.removeSubrange((last + 1)...)
            sources.removeSubrange((last + 1)...)
        }

        var frame = reflowed.frame
        frame.rows = rows
        frame.wraps = wraps
        frame.rowsAbove = 0
        frame.rowsBelow = 0
        frame.cursor = cursor
        self.frame = frame
        self.sources = sources
        startsMidLine = midLine
        anchor = sources.firstIndex { $0 >= source.scrollbar.offset } ?? sources.count
        let screenRow = source.scrollbar.total - source.scrollbar.length
        screenTop = reachesEnd ? (sources.firstIndex { $0 >= screenRow } ?? sources.count) : nil
        sourceRowsAbove = top + start
        sourceRowsBelow = reachesEnd ? 0 : max(0, source.scrollbar.total - (top + source.rows.count))
    }

    // MARK: Placing it in the whole scrollback

    /// Where the layout sits among the scrollback's rewrapped rows, with
    /// what lies outside it estimated at `ratio` rows per source row.
    public struct Placement: Equatable, Sendable {
        /// Rewrapped rows above the layout's first row (estimated).
        public var rowsAbove: Int
        /// All rewrapped rows: above, the layout's, below (estimated).
        public var totalRows: Int

        public init(rowsAbove: Int, totalRows: Int) {
            self.rowsAbove = rowsAbove
            self.totalRows = totalRows
        }
    }

    public func placement(ratio: Double) -> Placement {
        let above = Int((Double(sourceRowsAbove) * ratio).rounded())
        let below = Int((Double(sourceRowsBelow) * ratio).rounded())
        return Placement(rowsAbove: above, totalRows: above + frame.rows.count + below)
    }

    /// The anchor for showing row `row` at the top: the source row the
    /// viewport goes to (at most `highest`, the lowest row a viewport can
    /// be pinned at) and how many rewrapped rows below that row's first
    /// one `row` is. nil when `row` isn't in the layout.
    public func anchor(forRow row: Int, highest: Int) -> (sourceRow: Int, sub: Int)? {
        guard sources.indices.contains(row) else { return nil }
        let target = max(0, min(sources[row], highest))
        let first = sources.firstIndex { $0 >= target } ?? row
        return (target, row - first)
    }

    // MARK: How much to capture

    /// Overscan above the viewport for the next capture to cover row
    /// `row` from the start of its line (and `margin` more source rows),
    /// given the overscan this capture had. Grows (up to `limit`) when
    /// this capture didn't reach far enough to tell.
    public func overscanAbove(covering row: Int, margin: Int, current: Int, limit: Int) -> Int {
        let grown = min(limit, max(16, current * 2))
        if startsMidLine { return grown }
        // Wanted above the first row: more, unless there is nothing more.
        if row < 0 { return reachesTop ? min(limit, current) : grown }
        // Below the last row (all of it was blank): nothing new needed.
        guard row < sources.count else { return min(limit, current) }
        // The start of the row's line, in the capture's own indexing.
        var index = sources[row] - sourceTop
        while index > 0, sourceWraps[index - 1] { index -= 1 }
        // The line may start above the capture: look further up.
        if index == 0 && sourceTop > 0 { return grown }
        return min(limit, max(0, viewportIndex - index) + margin)
    }

    /// Overscan below the viewport for the next capture to reach row
    /// `row` (and `margin` more source rows), given the overscan this
    /// capture had and the viewport's height.
    public func overscanBelow(reaching row: Int, margin: Int, current: Int, viewportRows: Int, limit: Int) -> Int {
        if reachesEnd { return min(limit, current) }
        guard row < sources.count else { return min(limit, max(16, current * 2)) }
        let viewportTop = sourceTop + viewportIndex
        return min(limit, max(0, sources[row] - (viewportTop + viewportRows) + 1) + margin)
    }

    // MARK: Drawing a part

    /// Rows `start` up to `end` (clamped to the layout's: either may be
    /// outside it, or `end` before `start`) as a frame of their own, the
    /// cursor moved along (nil outside them).
    public func slice(from start: Int, to end: Int) -> ScreenFrame {
        let lower = max(0, min(start, frame.rows.count))
        let upper = max(lower, min(end, frame.rows.count))
        var part = frame
        part.rows = Array(frame.rows[lower..<upper])
        part.wraps = Array(frame.wraps[lower..<upper])
        if let cursor = frame.cursor, cursor.y >= lower, cursor.y < upper {
            part.cursor?.y = cursor.y - lower
        } else {
            part.cursor = nil
        }
        return part
    }
}
