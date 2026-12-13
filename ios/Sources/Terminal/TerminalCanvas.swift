import PigeonReplica
import UIKit

/// Font and cell size for drawing a terminal grid. One monospaced font
/// (the system's) in four faces; cells are as wide as its advance.
struct CellMetrics: Equatable {
    let size: CGFloat
    let regular: UIFont
    let bold: UIFont
    let italic: UIFont
    let boldItalic: UIFont
    let width: CGFloat
    let height: CGFloat
    let ascent: CGFloat

    init(size: CGFloat) {
        self.size = size
        regular = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        bold = UIFont.monospacedSystemFont(ofSize: size, weight: .bold)
        italic = Self.italicized(regular)
        boldItalic = Self.italicized(bold)
        width = ("M" as NSString).size(withAttributes: [.font: regular]).width
        height = ceil(regular.lineHeight)
        ascent = regular.ascender
    }

    /// Cell width per point of font size: picks the size that fits a
    /// number of columns into a width.
    static let widthPerPoint: CGFloat = CellMetrics(size: 100).width / 100

    func font(_ attributes: ScreenFrame.Attributes) -> UIFont {
        switch (attributes.contains(.bold), attributes.contains(.italic)) {
        case (true, true): return boldItalic
        case (true, false): return bold
        case (false, true): return italic
        case (false, false): return regular
        }
    }

    private static func italicized(_ font: UIFont) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    static func == (a: CellMetrics, b: CellMetrics) -> Bool { a.size == b.size }
}

/// Draws a `ScreenFrame`: cell backgrounds, text on the grid, decorations
/// and the cursor. Only rows that changed are redrawn.
final class TerminalCanvas: UIView {
    private(set) var screen = ScreenFrame.empty
    private(set) var metrics = CellMetrics(size: 10)
    var showsFocus = false {
        didSet { if showsFocus != oldValue, let cursor = screen.cursor { setNeedsDisplay(rowRect(cursor.y)) } }
    }
    /// What an input method is composing (pinyin, kana…): shown over the
    /// cursor until it is committed, and only on the phone — the Mac gets
    /// the committed text.
    var composition: TerminalComposition? {
        didSet { if composition != oldValue { placeComposition() } }
    }
    private let compositionView = CompositionView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .topLeft
        layer.drawsAsynchronously = false
        compositionView.isHidden = true
        addSubview(compositionView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ next: ScreenFrame, metrics nextMetrics: CellMetrics) {
        let old = screen
        screen = next
        backgroundColor = UIColor(next.background)
        defer { placeComposition() }
        if nextMetrics != metrics || old.cols != next.cols || old.rows.count != next.rows.count
            || old.rowsAbove != next.rowsAbove || old.background != next.background
            || old.foreground != next.foreground || old.scrollbar.offset != next.scrollbar.offset {
            metrics = nextMetrics
            setNeedsDisplay()
            return
        }
        for y in next.rows.indices where next.rows[y] != old.rows[y] {
            setNeedsDisplay(rowRect(y))
        }
        if old.cursor != next.cursor || old.cursorColor != next.cursorColor {
            if let cursor = old.cursor { setNeedsDisplay(rowRect(cursor.y)) }
            if let cursor = next.cursor { setNeedsDisplay(rowRect(cursor.y)) }
        }
    }

    /// Where the composition is drawn, in the canvas: on the cursor's row
    /// from its column, moved left if it would run off the right edge.
    /// Nil while nothing is composed or the cursor isn't on the canvas.
    var compositionFrame: CGRect? { compositionView.isHidden ? nil : compositionView.frame }

    private func placeComposition() {
        guard let composition, !composition.text.isEmpty, let cursor = screen.cursor,
              cursor.y < screen.rows.count else {
            compositionView.isHidden = true
            return
        }
        compositionView.update(composition, metrics: metrics,
                               foreground: UIColor(screen.foreground), background: UIColor(screen.background))
        let size = compositionView.intrinsicContentSize
        let x = min(CGFloat(cursor.x) * metrics.width, max(0, bounds.width - size.width))
        compositionView.frame = CGRect(x: x, y: CGFloat(cursor.y) * metrics.height, width: size.width, height: size.height)
        compositionView.isHidden = false
    }

    private func rowRect(_ y: Int) -> CGRect {
        CGRect(x: 0, y: CGFloat(y) * metrics.height, width: bounds.width, height: metrics.height)
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let background = UIColor(screen.background)
        context.setFillColor(background.cgColor)
        context.fill(rect)
        guard !screen.rows.isEmpty else { return }
        let first = max(0, Int(floor(rect.minY / metrics.height)))
        let last = min(screen.rows.count - 1, Int(ceil(rect.maxY / metrics.height)))
        guard first <= last else { return }
        for y in first...last { drawRow(y, in: context) }
        if let cursor = screen.cursor, (first...last).contains(cursor.y) { drawCursor(cursor, in: context) }
    }

    // MARK: Rows

    /// The cell's background after inverse video; nil = the default.
    private func background(of cell: ScreenFrame.Cell) -> ScreenFrame.Color? {
        cell.attributes.contains(.inverse) ? (cell.foreground ?? screen.foreground) : cell.background
    }

    private func colors(of cell: ScreenFrame.Cell) -> (fg: UIColor, bg: UIColor?) {
        let fg = cell.attributes.contains(.inverse) ? (cell.background ?? screen.background)
            : (cell.foreground ?? screen.foreground)
        var foreground = UIColor(fg)
        if cell.attributes.contains(.faint) { foreground = foreground.withAlphaComponent(0.55) }
        return (foreground, background(of: cell).map(UIColor.init))
    }

    private func drawRow(_ y: Int, in context: CGContext) {
        let row = screen.rows[y]
        let top = CGFloat(y) * metrics.height
        let cw = metrics.width

        // Backgrounds, merged into runs of one color.
        var x = 0
        while x < row.count {
            guard let bg = background(of: row[x]) else { x += 1; continue }
            var end = x + 1
            while end < row.count, background(of: row[end]) == bg { end += 1 }
            context.setFillColor(UIColor(bg).cgColor)
            context.fill(CGRect(x: CGFloat(x) * cw, y: top, width: CGFloat(end - x) * cw, height: metrics.height))
            x = end
        }

        // Text: runs of plain ASCII in one style are drawn together (the
        // font is monospaced, so they stay on the grid); anything else is
        // placed in its own cell, so fallback fonts can't push the rest of
        // the row off the grid.
        x = 0
        while x < row.count {
            let cell = row[x]
            if cell.width == 0 || cell.text.isEmpty || cell.attributes.contains(.invisible) {
                decorate(cell, x: x, top: top, width: Int(max(cell.width, 1)), in: context)
                x += 1
                continue
            }
            if Self.isPlainASCII(cell.text) {
                var end = x + 1
                var text = cell.text
                while end < row.count, Self.isPlainASCII(row[end].text), row[end].width == 1,
                      Self.sameLook(row[end], cell) {
                    text += row[end].text
                    end += 1
                }
                draw(text, style: cell, at: CGPoint(x: CGFloat(x) * cw, y: top))
                for column in x..<end { decorate(row[column], x: column, top: top, width: 1, in: context) }
                x = end
            } else {
                let span = CGFloat(max(cell.width, 1)) * cw
                drawFitted(cell.text, style: cell, in: CGRect(x: CGFloat(x) * cw, y: top, width: span,
                                                             height: metrics.height))
                decorate(cell, x: x, top: top, width: Int(max(cell.width, 1)), in: context)
                x += 1
            }
        }
    }

    private static func isPlainASCII(_ text: String) -> Bool {
        text.unicodeScalars.count == 1 && text.unicodeScalars.first!.value >= 0x20
            && text.unicodeScalars.first!.value < 0x7F
    }

    private static func sameLook(_ a: ScreenFrame.Cell, _ b: ScreenFrame.Cell) -> Bool {
        a.foreground == b.foreground && a.background == b.background && a.attributes == b.attributes
    }

    private func draw(_ text: String, style cell: ScreenFrame.Cell, at point: CGPoint) {
        (text as NSString).draw(at: point, withAttributes: [
            .font: metrics.font(cell.attributes),
            .foregroundColor: colors(of: cell).fg,
        ])
    }

    /// A character that may come from a fallback font: centered in its
    /// cells, shrunk if it would spill over.
    private func drawFitted(_ text: String, style cell: ScreenFrame.Cell, in box: CGRect) {
        var font = metrics.font(cell.attributes)
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colors(of: cell).fg]
        var size = (text as NSString).size(withAttributes: attributes)
        if size.width > box.width * 1.05 {
            font = font.withSize(font.pointSize * box.width / size.width)
            attributes[.font] = font
            size = (text as NSString).size(withAttributes: attributes)
        }
        let origin = CGPoint(x: box.minX + (box.width - size.width) / 2,
                             y: box.minY + (metrics.ascent - font.ascender))
        (text as NSString).draw(at: origin, withAttributes: attributes)
    }

    // MARK: Decorations

    private func decorate(_ cell: ScreenFrame.Cell, x: Int, top: CGFloat, width: Int, in context: CGContext) {
        guard cell.underline != .none || cell.attributes.contains(.strikethrough)
            || cell.attributes.contains(.overline) else { return }
        let left = CGFloat(x) * metrics.width
        let right = left + CGFloat(width) * metrics.width
        let thickness = max(1 / UIScreen.main.scale, metrics.size / 14)
        let fg = colors(of: cell).fg
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(thickness)

        func line(at y: CGFloat, color: UIColor) {
            context.setStrokeColor(color.cgColor)
            context.move(to: CGPoint(x: left, y: y))
            context.addLine(to: CGPoint(x: right, y: y))
            context.strokePath()
        }

        if cell.underline != .none {
            let color = cell.underlineColor.map(UIColor.init) ?? fg
            let y = top + metrics.ascent + thickness * 1.5
            switch cell.underline {
            case .double:
                line(at: y, color: color)
                line(at: y + thickness * 2, color: color)
            case .curly:
                context.setStrokeColor(color.cgColor)
                let amplitude = thickness * 1.2
                let step = metrics.width / 2
                context.move(to: CGPoint(x: left, y: y))
                var px = left
                var up = true
                while px < right {
                    context.addQuadCurve(to: CGPoint(x: min(px + step, right), y: y),
                                         control: CGPoint(x: px + step / 2, y: y + (up ? -amplitude : amplitude)))
                    px += step
                    up.toggle()
                }
                context.strokePath()
            case .dotted:
                context.setLineDash(phase: 0, lengths: [thickness, thickness * 2])
                line(at: y, color: color)
            case .dashed:
                context.setLineDash(phase: 0, lengths: [thickness * 4, thickness * 2])
                line(at: y, color: color)
            default:
                line(at: y, color: color)
            }
            context.setLineDash(phase: 0, lengths: [])
        }
        if cell.attributes.contains(.strikethrough) {
            line(at: top + metrics.height / 2, color: fg)
        }
        if cell.attributes.contains(.overline) {
            line(at: top + thickness, color: fg)
        }
    }

    // MARK: Cursor

    private func drawCursor(_ cursor: ScreenFrame.Cursor, in context: CGContext) {
        let row = screen.rows[cursor.y]
        var x = cursor.x
        if cursor.wideTail, x > 0 { x -= 1 }
        let cell = x < row.count ? row[x] : .blank
        let width = CGFloat(max(cell.width, 1)) * metrics.width
        let box = CGRect(x: CGFloat(x) * metrics.width, y: CGFloat(cursor.y) * metrics.height,
                         width: width, height: metrics.height)
        let color = UIColor(screen.cursorColor ?? screen.foreground)
        let thin = max(1, metrics.size / 8)
        context.saveGState()
        defer { context.restoreGState() }
        switch cursor.style {
        case .block where showsFocus:
            context.setFillColor(color.cgColor)
            context.fill(box)
            if !cell.text.isEmpty {
                var inverted = cell
                inverted.foreground = screen.background
                inverted.background = nil
                inverted.attributes.remove(.inverse)
                if Self.isPlainASCII(cell.text) {
                    draw(cell.text, style: inverted, at: box.origin)
                } else {
                    drawFitted(cell.text, style: inverted, in: box)
                }
            }
        case .block, .hollowBlock:
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(thin / 1.5)
            context.stroke(box.insetBy(dx: thin / 3, dy: thin / 3))
        case .bar:
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: box.minX, y: box.minY, width: thin, height: box.height))
        case .underline:
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: box.minX, y: box.maxY - thin, width: box.width, height: thin))
        }
    }
}

/// Text an input method is composing, and the part of it selected (the
/// syllable being converted, or the caret: UTF-16, as UIKit counts).
struct TerminalComposition: Equatable {
    var text = ""
    var selection = NSRange(location: 0, length: 0)
}

/// The composition drawn in the terminal's font and colors, underlined
/// (the selected part more heavily), as input methods show it.
private final class CompositionView: UIView {
    private var composition = TerminalComposition()
    private var metrics = CellMetrics(size: 10)
    private var foreground = UIColor.white

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ composition: TerminalComposition, metrics: CellMetrics, foreground: UIColor, background: UIColor) {
        self.composition = composition
        self.metrics = metrics
        self.foreground = foreground
        backgroundColor = background
        invalidateIntrinsicContentSize()
        setNeedsDisplay()
    }

    private var attributes: [NSAttributedString.Key: Any] { [.font: metrics.regular, .foregroundColor: foreground] }

    override var intrinsicContentSize: CGSize {
        let width = (composition.text as NSString).size(withAttributes: attributes).width
        return CGSize(width: ceil(width) + 1, height: metrics.height)
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let text = composition.text as NSString
        text.draw(at: .zero, withAttributes: attributes)
        let thin = max(1 / UIScreen.main.scale, metrics.size / 14)
        let y = metrics.ascent + thin * 2
        context.setFillColor(foreground.cgColor)
        context.fill(CGRect(x: 0, y: y, width: bounds.width, height: thin))
        let selection = NSIntersectionRange(composition.selection, NSRange(location: 0, length: text.length))
        if selection.length > 0 {
            let start = text.substring(to: selection.location).size(withAttributes: attributes).width
            let width = text.substring(with: selection).size(withAttributes: attributes).width
            context.fill(CGRect(x: start, y: y, width: width, height: thin * 2.5))
        }
    }
}

extension UIColor {
    convenience init(_ color: ScreenFrame.Color) {
        self.init(red: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: 1)
    }

    /// Dark enough that what is drawn on it should be light (relative
    /// luminance below the middle grey's).
    var isDark: Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return true }
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b) < 0.18
    }
}
