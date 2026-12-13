import PigeonReplica
import UIKit

/// The grid layout: the Mac's grid drawn at a font size that fits its
/// width (pinch to zoom in, then pan). Vertically the scroll view spans
/// the whole scrollback; the replica's viewport follows the visible part,
/// and rows above it come from overscan when the phone has room for more
/// rows than the Mac.
struct GridState {
    var metrics = CellMetrics(size: 10)
    var zoom: CGFloat = 1
    var screen = ScreenFrame.empty
    var follow = true
    var wantedRow: Int?
    var pinchStart: (zoom: CGFloat, point: CGPoint, anchor: CGPoint)?
    /// For a while after input, frames bring the cursor's column into
    /// view when zoomed in: typing shows where it goes. A while, not one
    /// frame: the echo that moves the cursor arrives a round trip later,
    /// after frames that still show it where it was. Dragging cancels it.
    var revealUntil: CFTimeInterval = 0
    static let revealWindow: CFTimeInterval = 2
    static let maxFontSize: CGFloat = 30
}

extension TerminalView {
    /// Under the stream's lock: where the replica's viewport goes and what
    /// to capture.
    func prepareGridCapture(_ screen: ReplicaScreen, replica: ReplicaTerminal) {
        let viewport = replica.scrollbar.length
        screen.overscanAbove = max(0, visibleRows(of: grid.metrics.height) - viewport) + 1
        screen.overscanBelow = 0
        if grid.follow {
            replica.scrollToBottom()
        } else if let wanted = grid.wantedRow {
            replica.scroll(toRow: wanted)
        }
        grid.wantedRow = nil
    }

    func showGrid(_ frame: ScreenFrame) {
        let reshaped = frame.cols != grid.screen.cols
        grid.screen = frame
        if reshaped || grid.metrics.size == 0 { fitGridFont() }
        layoutGrid()
        revealCursorColumn()
        canvas.show(frame, metrics: grid.metrics)
    }

    /// The font size that fits the grid's width, times the zoom.
    private func fitGridFont() {
        guard grid.screen.cols > 0, bounds.width > 0 else { return }
        let fit = bounds.width / (CGFloat(grid.screen.cols) * CellMetrics.widthPerPoint)
        let size = min(GridState.maxFontSize, max(fit, fit * grid.zoom))
        if abs(size - grid.metrics.size) > 0.01 { grid.metrics = CellMetrics(size: size) }
    }

    private func layoutGrid() {
        let screen = grid.screen
        guard screen.cols > 0 else { return }
        let metrics = grid.metrics
        let width = CGFloat(screen.cols) * metrics.width
        let total = max(screen.scrollbar.total, screen.rows.count - screen.rowsAbove)
        settingOffset = true
        defer { settingOffset = false }
        contentSize = CGSize(width: width, height: CGFloat(total) * metrics.height)
        let top = CGFloat(screen.scrollbar.offset - screen.rowsAbove) * metrics.height
        canvas.frame = CGRect(x: 0, y: top, width: width, height: CGFloat(screen.rows.count) * metrics.height)
        if grid.follow { scrollToBottomEdge() }
    }

    private func scrollToBottomEdge() {
        let target = CGPoint(x: contentOffset.x, y: maxOffsetY)
        if contentOffset != target { contentOffset = target }
    }

    func layoutGridSubviews() {
        let size = grid.metrics.size
        fitGridFont()
        if grid.metrics.size != size || canvas.frame.width == 0 {
            layoutGrid()
            refresh = true
        } else if grid.follow, !isTracking, !isDecelerating {
            settingOffset = true
            scrollToBottomEdge()
            settingOffset = false
        }
        if visibleRows(of: grid.metrics.height) > grid.screen.rows.count { refresh = true }
    }

    func gridDidScroll() {
        let metrics = grid.metrics
        guard metrics.height > 0, grid.screen.cols > 0 else { return }
        grid.follow = contentOffset.y >= maxOffsetY - metrics.height / 2
        if !grid.follow {
            // Put the replica's viewport so it (plus overscan above)
            // covers what's visible.
            let viewport = grid.screen.scrollbar.length
            let top = Int(floor(contentOffset.y / metrics.height))
            let visible = visibleRows(of: metrics.height)
            grid.wantedRow = max(0, min(top + max(0, visible - viewport), grid.screen.scrollbar.total - viewport))
        }
        refresh = true
    }

    func gridPinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            let point = pinch.location(in: self)
            grid.pinchStart = (grid.zoom, point, CGPoint(x: point.x / max(contentSize.width, 1),
                                                         y: point.y / max(contentSize.height, 1)))
        case .changed:
            guard let start = grid.pinchStart else { return }
            // Keep the content under the fingers where it was.
            let finger = pinch.location(in: self)
            zoom(to: start.zoom * pinch.scale, keeping: start.anchor,
                 at: CGPoint(x: finger.x - contentOffset.x, y: finger.y - contentOffset.y))
        default:
            grid.pinchStart = nil
        }
    }

    /// Zooms the grid to `level` (1 = it fits the width), with the content
    /// point at `anchor` (fractions of the content size) placed at `point`
    /// on screen. The pinch gesture and automation both come here.
    func zoom(to level: CGFloat, keeping anchor: CGPoint, at point: CGPoint) {
        guard grid.screen.cols > 0, bounds.width > 0 else { return }
        let fit = bounds.width / (CGFloat(grid.screen.cols) * CellMetrics.widthPerPoint)
        grid.zoom = max(1, min(level, GridState.maxFontSize / max(fit, 1)))
        fitGridFont()
        layoutGrid()
        let anchored = CGPoint(x: anchor.x * contentSize.width, y: anchor.y * contentSize.height)
        contentOffset = CGPoint(x: max(0, min(anchored.x - point.x, maxOffsetX)),
                                y: max(minOffsetY, min(anchored.y - point.y, maxOffsetY)))
        canvas.show(grid.screen, metrics: grid.metrics)
        refresh = true
    }

    /// The zoom level, and the visible part of the content (for automation).
    var zoomState: (level: CGFloat, fontSize: CGFloat, contentWidth: CGFloat, visible: CGRect) {
        let size = shownLayout == .grid ? grid.metrics.size : fit.metrics.size
        return (grid.zoom, size, contentSize.width, CGRect(origin: contentOffset, size: bounds.size))
    }

    private func revealCursorColumn() {
        guard CACurrentMediaTime() < grid.revealUntil, let cursor = grid.screen.cursor, maxOffsetX > 0 else { return }
        let metrics = grid.metrics
        let left = CGFloat(cursor.x) * metrics.width
        let margin = metrics.width * 4
        var x = contentOffset.x
        if left < x + margin { x = left - margin }
        if left + metrics.width > x + bounds.width - margin { x = left + metrics.width - bounds.width + margin }
        x = max(0, min(x, maxOffsetX))
        if x != contentOffset.x {
            settingOffset = true
            contentOffset.x = x
            settingOffset = false
        }
    }
}
