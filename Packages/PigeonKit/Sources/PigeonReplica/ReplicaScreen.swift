import Foundation
import GhosttyVt

/// What a replica's viewport looks like, as plain values a renderer can
/// draw on any thread: rows of cells with resolved colors and styles, the
/// cursor, the default colors, and where the viewport is in the
/// scrollback. Built from the VT core's render state, so it is exactly
/// what Ghostty would draw, minus fonts.
public struct ScreenFrame: Equatable, Sendable {
    public struct Color: Equatable, Hashable, Sendable {
        public var r: UInt8, g: UInt8, b: UInt8
        public init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }
    }

    public struct Attributes: OptionSet, Equatable, Hashable, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
        public static let bold = Attributes(rawValue: 1 << 0)
        public static let italic = Attributes(rawValue: 1 << 1)
        public static let faint = Attributes(rawValue: 1 << 2)
        public static let blink = Attributes(rawValue: 1 << 3)
        public static let inverse = Attributes(rawValue: 1 << 4)
        public static let invisible = Attributes(rawValue: 1 << 5)
        public static let strikethrough = Attributes(rawValue: 1 << 6)
        public static let overline = Attributes(rawValue: 1 << 7)
    }

    public enum Underline: UInt8, Sendable {
        case none, single, double, curly, dotted, dashed
    }

    public struct Cell: Equatable, Sendable {
        /// The grapheme cluster; empty for a blank cell and for the second
        /// half of a wide character.
        public var text: String
        /// Columns the text covers: 1, 2 for a wide character, 0 for a
        /// spacer (nothing to draw but its background): after a wide
        /// character, or at the end of a soft-wrapped row whose next wide
        /// character didn't fit.
        public var width: UInt8
        /// nil: the terminal's default.
        public var foreground: Color?
        public var background: Color?
        public var attributes: Attributes
        public var underline: Underline
        public var underlineColor: Color?

        public static let blank = Cell(text: "", width: 1, foreground: nil, background: nil,
                                       attributes: [], underline: .none, underlineColor: nil)
    }

    public struct Cursor: Equatable, Sendable {
        public enum Style: Sendable { case block, hollowBlock, bar, underline }
        public var x: Int
        public var y: Int
        public var style: Style
        public var blinking: Bool
        /// On the second half of a wide character (draw it over both).
        public var wideTail: Bool
    }

    public var cols: Int
    /// The captured rows, top to bottom: `rowsAbove` rows of scrollback
    /// above the viewport (overscan), the viewport's rows, then
    /// `rowsBelow` rows below it (only when the viewport is scrolled up).
    public var rows: [[Cell]]
    /// Per row: whether it soft-wraps into the next one (the line went on
    /// past the right edge). Rows joined by these are the lines programs
    /// printed, which is what reflowing rewraps.
    public var wraps: [Bool]
    public var rowsAbove: Int
    public var rowsBelow: Int = 0
    /// The alternate screen is showing (vim, htop, less): drawn for the
    /// grid's exact size, not reflowed.
    public var alternateScreen: Bool
    public var background: Color
    public var foreground: Color
    /// nil: draw the cursor in the foreground color.
    public var cursorColor: Color?
    /// nil when hidden or outside the viewport. Its `y` indexes `rows`.
    public var cursor: Cursor?
    public var scrollbar: ReplicaTerminal.Scrollbar

    public static let empty = ScreenFrame(
        cols: 0, rows: [], wraps: [], rowsAbove: 0, alternateScreen: false, background: Color(r: 0, g: 0, b: 0),
        foreground: Color(r: 255, g: 255, b: 255), cursorColor: nil, cursor: nil,
        scrollbar: .init(total: 0, offset: 0, length: 0))

    /// The viewport's characters, one line per row, trailing blanks
    /// trimmed (what `pigeonctl text --viewport` shows for the Mac).
    public var plainText: String {
        rows.dropFirst(rowsAbove).dropLast(rowsBelow).map { row in
            var line = ""
            for cell in row where cell.width != 0 { line += cell.text.isEmpty ? " " : cell.text }
            while line.last == " " { line.removeLast() }
            return line
        }.joined(separator: "\n")
    }
}

/// Keeps a `ScreenFrame` in step with a replica, rebuilding only the rows
/// the VT core marked dirty.
///
/// Honors synchronized output: when a program starts a hold, the frame is
/// captured at that moment (from inside `ReplicaTerminal.write`) and kept
/// until the hold ends, so a TUI redrawing itself never shows half drawn.
/// A hold longer than `holdLimit` is ignored from then on (a program that
/// died mid-frame must not freeze the screen); the replica's mode is left
/// alone, since it has to stay identical to the Mac's.
///
/// Not thread-safe: use it under the same lock as its replica. `frame` is
/// a value and can be handed to another thread.
public final class ReplicaScreen {
    public static let holdLimit: TimeInterval = 1

    public private(set) var frame = ScreenFrame.empty
    /// Increases whenever `frame` changes.
    public private(set) var version = 0

    private var renderState: GhosttyRenderState?
    private var rowIterator: GhosttyRenderStateRowIterator?
    private var rowCells: GhosttyRenderStateRowCells?
    private weak var source: ReplicaTerminal?
    private var holdStarted: Date?
    private var appliedOverscan = (above: 0, below: 0)

    /// Rows of scrollback to capture above the viewport (when the phone
    /// shows more rows than the Mac's grid has, or rewraps lines that
    /// start above it). Takes effect on the next update.
    public var overscanAbove = 0
    /// Rows to capture below the viewport, when it is scrolled up (the
    /// phone's rewrapped view around a place in the scrollback). Takes
    /// effect on the next update.
    public var overscanBelow = 0

    /// A program is holding the screen: `update` keeps the captured frame
    /// until the hold ends or `holdLimit` passes, so keep calling it.
    public var isHolding: Bool { holdStarted != nil }

    public init() {}

    deinit { release() }

    private func release() {
        if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
        if let renderState { ghostty_render_state_free(renderState) }
        rowCells = nil; rowIterator = nil; renderState = nil
    }

    /// Bring the frame up to date with `replica`, unless a program is
    /// holding the screen. Returns whether the frame changed.
    @discardableResult
    public func update(from replica: ReplicaTerminal) -> Bool {
        if source !== replica { adopt(replica) }
        if let holdStarted {
            if Date().timeIntervalSince(holdStarted) < Self.holdLimit { return false }
            self.holdStarted = nil
        }
        return capture(replica)
    }

    /// A new replica (first snapshot, or a resync replaced it): start over
    /// with a fresh render state, and follow its holds.
    private func adopt(_ replica: ReplicaTerminal) {
        source?.holdHandler = nil
        release()
        var state: GhosttyRenderState?
        var iterator: GhosttyRenderStateRowIterator?
        var cells: GhosttyRenderStateRowCells?
        _ = ghostty_render_state_new(nil, &state)
        _ = ghostty_render_state_row_iterator_new(nil, &iterator)
        _ = ghostty_render_state_row_cells_new(nil, &cells)
        renderState = state; rowIterator = iterator; rowCells = cells
        appliedOverscan = (0, 0)
        source = replica
        frame.rows = []
        holdStarted = replica.isHolding ? Date() : nil
        replica.holdHandler = { [weak self, weak replica] held in
            guard let self, let replica else { return }
            if held {
                // The frame the program wants left on screen, exactly now.
                self.capture(replica)
                self.holdStarted = Date()
            } else {
                self.holdStarted = nil
            }
        }
    }

    @discardableResult
    private func capture(_ replica: ReplicaTerminal) -> Bool {
        guard let renderState, let rowIterator, let rowCells else { return false }
        if overscanAbove != appliedOverscan.above || overscanBelow != appliedOverscan.below {
            var request = GhosttyRenderStateOverscan(above: UInt16(clamping: overscanAbove),
                                                     below: UInt16(clamping: overscanBelow))
            _ = ghostty_render_state_set(renderState, GHOSTTY_RENDER_STATE_OPTION_OVERSCAN, &request)
            appliedOverscan = (overscanAbove, overscanBelow)
        }
        guard ghostty_render_state_update(renderState, replica.handle) == GHOSTTY_SUCCESS else { return false }

        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)
        var cols: UInt16 = 0, rows: UInt16 = 0
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLS, &cols)
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows)
        var captured = GhosttyRenderStateOverscan()
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_OVERSCAN, &captured)
        let above = Int(captured.above)
        let below = Int(captured.below)
        let scrollbar = replica.scrollbar
        let reshaped = Int(cols) != frame.cols || Int(rows) + above + below != frame.rows.count
            || above != frame.rowsAbove || below != frame.rowsBelow
        if dirty == GHOSTTY_RENDER_STATE_DIRTY_FALSE && !reshaped && scrollbar == frame.scrollbar {
            return false
        }

        var next = frame
        next.scrollbar = scrollbar
        if reshaped {
            next.cols = Int(cols)
            next.rowsAbove = above
            next.rowsBelow = below
            next.rows = Array(repeating: Array(repeating: .blank, count: Int(cols)), count: Int(rows) + above + below)
            next.wraps = Array(repeating: false, count: Int(rows) + above + below)
        }
        next.alternateScreen = replica.isAlternateScreen

        var colors = GhosttyRenderStateColors()
        colors.size = MemoryLayout<GhosttyRenderStateColors>.size
        if ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) == GHOSTTY_SUCCESS {
            next.background = Self.color(colors.background)
            next.foreground = Self.color(colors.foreground)
            next.cursorColor = colors.cursor_has_value ? Self.color(colors.cursor) : nil
        }
        let palette = withUnsafeBytes(of: colors.palette) { raw in
            Array(raw.bindMemory(to: GhosttyColorRgb.self))
        }

        var iterator: GhosttyRenderStateRowIterator? = rowIterator
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &iterator)
        let everything = reshaped || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL
        var y = 0
        while ghostty_render_state_row_iterator_next(rowIterator) {
            defer { y += 1 }
            guard y < next.rows.count else { break }
            if !everything {
                var rowDirty = false
                _ = ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, &rowDirty)
                if !rowDirty { continue }
            }
            var cells: GhosttyRenderStateRowCells? = rowCells
            guard ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells) == GHOSTTY_SUCCESS
            else { continue }
            next.rows[y] = readRow(rowCells, cols: Int(cols), palette: palette)
            var raw: GhosttyRow = 0
            var wraps = false
            if ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &raw) == GHOSTTY_SUCCESS {
                _ = ghostty_row_get(raw, GHOSTTY_ROW_DATA_WRAP, &wraps)
            }
            next.wraps[y] = wraps
        }

        next.cursor = Self.cursor(renderState, cols: Int(cols), rows: Int(rows))
        next.cursor?.y += above
        _ = ghostty_render_state_clean(renderState)

        guard next != frame else { return false }
        frame = next
        version += 1
        return true
    }

    private func readRow(_ cells: GhosttyRenderStateRowCells, cols: Int,
                         palette: [GhosttyColorRgb]) -> [ScreenFrame.Cell] {
        var row: [ScreenFrame.Cell] = []
        row.reserveCapacity(cols)
        var codepoints = [UInt32](repeating: 0, count: 16)
        while ghostty_render_state_row_cells_next(cells), row.count < cols {
            var cell = ScreenFrame.Cell.blank

            var raw: GhosttyCell = 0
            if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw) == GHOSTTY_SUCCESS {
                var wide = GHOSTTY_CELL_WIDE_NARROW
                _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
                switch wide {
                case GHOSTTY_CELL_WIDE_WIDE: cell.width = 2
                case GHOSTTY_CELL_WIDE_SPACER_TAIL, GHOSTTY_CELL_WIDE_SPACER_HEAD: cell.width = 0
                default: cell.width = 1
                }
            }

            var length: UInt32 = 0
            _ = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &length)
            if length > 0 {
                if Int(length) > codepoints.count { codepoints = [UInt32](repeating: 0, count: Int(length)) }
                codepoints.withUnsafeMutableBufferPointer { buffer in
                    _ = ghostty_render_state_row_cells_get(
                        cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, buffer.baseAddress)
                }
                var scalars = String.UnicodeScalarView()
                for value in codepoints.prefix(Int(length)) {
                    if let scalar = Unicode.Scalar(value) { scalars.append(scalar) }
                }
                cell.text = String(scalars)
            }

            var rgb = GhosttyColorRgb()
            if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &rgb) == GHOSTTY_SUCCESS {
                cell.foreground = Self.color(rgb)
            }
            if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &rgb) == GHOSTTY_SUCCESS {
                cell.background = Self.color(rgb)
            }

            var styled = false
            _ = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &styled)
            if styled {
                var style = GhosttyStyle()
                style.size = MemoryLayout<GhosttyStyle>.size
                if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style) == GHOSTTY_SUCCESS {
                    var attributes: ScreenFrame.Attributes = []
                    if style.bold { attributes.insert(.bold) }
                    if style.italic { attributes.insert(.italic) }
                    if style.faint { attributes.insert(.faint) }
                    if style.blink { attributes.insert(.blink) }
                    if style.inverse { attributes.insert(.inverse) }
                    if style.invisible { attributes.insert(.invisible) }
                    if style.strikethrough { attributes.insert(.strikethrough) }
                    if style.overline { attributes.insert(.overline) }
                    cell.attributes = attributes
                    cell.underline = ScreenFrame.Underline(rawValue: UInt8(clamping: style.underline)) ?? .single
                    cell.underlineColor = Self.resolve(style.underline_color, palette: palette)
                }
            }
            row.append(cell)
        }
        while row.count < cols { row.append(.blank) }
        return row
    }

    private static func cursor(_ state: GhosttyRenderState, cols: Int, rows: Int) -> ScreenFrame.Cursor? {
        var cursor = GhosttyRenderStateCursor()
        cursor.size = MemoryLayout<GhosttyRenderStateCursor>.size
        guard ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor) == GHOSTTY_SUCCESS,
              cursor.visible, cursor.viewport_has_value,
              Int(cursor.viewport_x) < cols, Int(cursor.viewport_y) < rows
        else { return nil }
        let style: ScreenFrame.Cursor.Style
        switch cursor.visual_style {
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BAR: style = .bar
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_UNDERLINE: style = .underline
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BLOCK_HOLLOW: style = .hollowBlock
        default: style = .block
        }
        return ScreenFrame.Cursor(x: Int(cursor.viewport_x), y: Int(cursor.viewport_y), style: style,
                                  blinking: cursor.blinking, wideTail: cursor.wide_tail)
    }

    private static func color(_ rgb: GhosttyColorRgb) -> ScreenFrame.Color {
        ScreenFrame.Color(r: rgb.r, g: rgb.g, b: rgb.b)
    }

    private static func resolve(_ color: GhosttyStyleColor, palette: [GhosttyColorRgb]) -> ScreenFrame.Color? {
        switch color.tag {
        case GHOSTTY_STYLE_COLOR_RGB: return Self.color(color.value.rgb)
        case GHOSTTY_STYLE_COLOR_PALETTE:
            let index = Int(color.value.palette)
            return index < palette.count ? Self.color(palette[index]) : nil
        default: return nil
        }
    }
}
