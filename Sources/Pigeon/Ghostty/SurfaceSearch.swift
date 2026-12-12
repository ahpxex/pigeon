import AppKit
import GhosttyKit

/// Text-probe primitives for scrollback search, built entirely on the
/// embedder API (no kernel changes):
///
/// - `ghostty_surface_read_text` with SCREEN-space rectangle selections
///   dumps arbitrary row ranges; rectangle mode emits exactly one output
///   line per screen row (soft-wrapped rows are NOT merged), so line
///   index == row index.
/// - The returned `ghostty_text_s` carries viewport info when the
///   selection intersects it: `offset_start` is the clamped top-left as
///   a viewport cell offset (row*cols+col) and `tl_px_x/y` are unscaled
///   view coordinates — enough to place highlight overlays.
/// - `ghostty_surface_binding_action` performs `scroll_to_bottom` /
///   `scroll_page_lines:N` for exact row-precise scrolling.
///
/// Wide characters occupy two cells but dump as one character; column
/// math therefore goes through display-width prefix sums (see
/// TerminalSearchModel).
extension Ghostty.SurfaceView {
    struct SearchGrid {
        let rows: Int
        let cols: Int
    }

    /// Current terminal grid dimensions.
    func searchGrid() -> SearchGrid? {
        guard let surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return nil }
        return SearchGrid(rows: Int(size.rows), cols: Int(size.columns))
    }

    /// Dump screen-space rows [first...last] as text. A rectangle
    /// selection gives one line per row; a plain one joins soft-wrapped
    /// rows the way a copy would. Returns nil when the range is outside
    /// the screen (used to discover the total row count).
    func readScreenRows(
        _ first: Int, _ last: Int, cols: Int, rectangle: Bool = true
    ) -> String? {
        guard let surface, first >= 0, last >= first else { return nil }
        var text = ghostty_text_s()
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_SCREEN,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: 0, y: UInt32(first)),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_SCREEN,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: UInt32(cols - 1), y: UInt32(last)),
            rectangle: rectangle)
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text else { return nil }
        return String(cString: ptr)
    }

    /// The last `lines` lines of the screen (scrollback + viewport),
    /// soft-wrapped rows joined, right-trimmed, trailing blank lines
    /// dropped, optionally capped to the last `maxCharacters`
    /// characters. Reads only the rows it needs — a full-scrollback dump
    /// costs megabytes on a long-lived tab.
    func screenTail(lines count: Int, maxCharacters: Int? = nil) -> String {
        guard count > 0, let grid = searchGrid() else { return "" }
        let total = totalScreenRows(cols: grid.cols, viewportRows: grid.rows)
        // Up to a screenful of blank rows can sit below the cursor, and
        // wrapped lines span several rows: start with count + a screenful
        // and widen until the window holds `count` whole lines.
        var window = count + grid.rows
        var lines: [String] = []
        while true {
            let first = max(0, total - window)
            guard let text = readScreenRows(first, total - 1, cols: grid.cols, rectangle: false)
            else { return "" }
            lines = text.components(separatedBy: "\n").map { line in
                line.lastIndex(where: { !$0.isWhitespace }).map { String(line[...$0]) } ?? ""
            }
            while lines.last?.isEmpty == true { lines.removeLast() }
            // A window that starts mid-screen may start mid-line.
            if first > 0, !lines.isEmpty { lines.removeFirst() }
            if lines.count >= count || first == 0 { break }
            window *= 2
        }
        var tail = lines.suffix(count).joined(separator: "\n")
        if let maxCharacters, tail.count > maxCharacters {
            tail = String(tail.suffix(maxCharacters))
        }
        return tail
    }

    /// Dump the visible viewport, one line per row, plus the content
    /// origin (left padding) in view points. Coordinates must be EXACT:
    /// the TOP_LEFT/BOTTOM_RIGHT coord shortcuts return pins whose x is
    /// not the row edge, which collapses rectangle dumps to one column.
    func readViewport(rows: Int, cols: Int) -> (text: String, originX: Double)? {
        guard let surface, rows > 0, cols > 0 else { return nil }
        var text = ghostty_text_s()
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: 0, y: 0),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: UInt32(cols - 1), y: UInt32(rows - 1)),
            rectangle: true)
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text else { return nil }
        return (String(cString: ptr), text.tl_px_x)
    }

    /// Where a screen-space cell range currently sits in the viewport,
    /// or nil when it is scrolled out of view. Returns viewport row/col
    /// of the range start (clamped by the kernel if partially visible).
    func viewportPosition(row: Int, col: Int, length: Int, cols: Int) -> (row: Int, col: Int)? {
        guard let surface, row >= 0, col >= 0, length > 0 else { return nil }
        var text = ghostty_text_s()
        let endX = min(col + length - 1, cols - 1)
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_SCREEN,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: UInt32(col), y: UInt32(row)),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_SCREEN,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: UInt32(endX), y: UInt32(row)),
            rectangle: true)
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        // tl_px == -1 marks "selection does not intersect the viewport".
        guard text.tl_px_x >= 0 else { return nil }
        let offset = Int(text.offset_start)
        return (offset / cols, offset % cols)
    }

    /// Total rows in screen space (scrollback + viewport), discovered by
    /// binary-searching the largest readable row.
    func totalScreenRows(cols: Int, viewportRows: Int) -> Int {
        // Grow an upper bound first; reads past the end fail.
        var hi = max(viewportRows, 64)
        while readScreenRows(hi, hi, cols: cols) != nil {
            if hi > 4_000_000 { return hi }  // safety valve
            hi *= 2
        }
        var lo = 0  // lo = known readable (row 0 always exists), hi = known unreadable
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if readScreenRows(mid, mid, cols: cols) != nil { lo = mid } else { hi = mid }
        }
        return lo + 1
    }

    @discardableResult
    func performBinding(_ action: String) -> Bool {
        guard let surface else { return false }
        return action.withCString {
            ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count))
        }
    }

    /// Scroll the viewport down by `delta` rows (negative = up), exactly.
    func scrollLines(_ delta: Int) {
        var remaining = delta
        // scroll_page_lines takes an i16; chunk huge jumps.
        while remaining != 0 {
            let step = max(-30_000, min(30_000, remaining))
            performBinding("scroll_page_lines:\(step)")
            remaining -= step
        }
    }

    func scrollToBottom() {
        performBinding("scroll_to_bottom")
    }

    /// Whether the viewport sits at the live bottom of the screen (no
    /// scrollback above the visible area). Cheap probe: compare the
    /// viewport's bottom row text with the screen's bottom row — there
    /// is no kernel callback for scroll position, so this is sampled
    /// by whoever needs it (the scroll-to-bottom overlay button).
    func isScrolledToBottom() -> Bool {
        guard let surface, let grid = searchGrid() else { return true }
        let total = totalScreenRows(cols: grid.cols, viewportRows: grid.rows)
        let last = max(0, total - 1)
        guard let viewport = readViewport(rows: grid.rows, cols: grid.cols)?.text,
              let lastLine = readScreenRows(last, last, cols: grid.cols)
        else { return true }
        let viewportBottom = viewport.components(separatedBy: "\n").last ?? ""
        return viewportBottom.trimmingCharacters(in: .whitespaces)
            == lastLine.trimmingCharacters(in: .whitespaces)
    }

    /// Top window padding in view points (config window-padding-y);
    /// content rows start below it.
    static func windowPaddingY() -> Double {
        guard let config = Ghostty.App.shared.config else { return 2 }
        var value: UInt32 = 2
        let key = "window-padding-y"
        _ = withUnsafeMutablePointer(to: &value) { ptr in
            ghostty_config_get(config, ptr, key, UInt(key.count))
        }
        return Double(value)
    }
}
