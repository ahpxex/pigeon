import PigeonReplica
import UIKit

/// The fit layout: the primary screen's lines rewrapped to the phone's
/// width (PhoneLayout) at a size the user picks by pinching.
///
/// The scroll view's content is the whole scrollback in rewrapped rows,
/// but only the capture around the visible part is known exactly; the
/// rest is estimated (rows per source row, measured at the live end).
/// Scrolled up, the place — the row at the top of the readable part,
/// below the navigation bar — is the replica's viewport (the VT core
/// keeps it on its rows while output arrives) plus `sub` rewrapped rows
/// and `frac` points: every frame puts the content offset back on that place, so
/// estimates changing above it never move what is on screen. At the end,
/// the view follows new output, with the last row with content (or the
/// cursor) at the bottom — or, when what is on the Mac's screen is
/// shorter than the phone's, with the screen's top row at the top, as
/// in a terminal (the prompt after `clear`).
struct FitState {
    static let fontSizeKey = "fitFontSize"
    static let defaultFontSize: CGFloat = 13
    static let fontSizes: ClosedRange<CGFloat> = 7...30
    /// Space between the text and the screen's edges.
    static let inset: CGFloat = 6

    var metrics = CellMetrics(size: FitState.storedFontSize)
    var following = true
    /// Scrolled up: rewrapped rows from the first row of the viewport's
    /// top source row to the top of the screen, and points into that row.
    var sub = 0
    var frac: CGFloat = 0
    /// Where the replica's viewport goes on the next capture.
    var wantedRow: Int?
    /// Source rows to capture beyond the viewport (PhoneLayout says how
    /// many the next capture needs).
    var overscanAbove = 64
    var overscanBelow = 64
    static let overscanLimit = 2048
    /// Rewrapped rows per source row, for the scrollback outside the
    /// capture. Measured while following; kept while scrolled up, so the
    /// content's height doesn't change under a drag.
    var ratio: Double?
    var layout: PhoneLayout?
    var placement = PhoneLayout.Placement(rowsAbove: 0, totalRows: 0)
    var cols = 0
    /// The view's size the layout was made for.
    var laidOutSize = CGSize.zero
    var pinchStartSize: CGFloat?

    static var storedFontSize: CGFloat {
        let stored = UserDefaults.standard.double(forKey: fontSizeKey)
        return stored > 0 ? min(max(CGFloat(stored), fontSizes.lowerBound), fontSizes.upperBound) : defaultFontSize
    }
}

extension TerminalView {
    /// Under the stream's lock: where the replica's viewport goes and what
    /// to capture.
    func prepareFitCapture(_ screen: ReplicaScreen, replica: ReplicaTerminal) {
        if fit.following {
            replica.scrollToBottom()
        } else if let wanted = fit.wantedRow {
            replica.scroll(toRow: wanted)
        }
        fit.wantedRow = nil
        screen.overscanAbove = fit.overscanAbove
        screen.overscanBelow = fit.following ? 0 : fit.overscanBelow
    }

    /// Columns at the current size: as many as fit, at most the Mac's
    /// (wider than that, the grid is already the layout).
    private func fitColumns(macColumns: Int) -> Int {
        let available = bounds.width - 2 * FitState.inset
        let columns = max(8, Int(available / max(fit.metrics.width, 1)))
        return macColumns > 0 ? min(columns, macColumns) : columns
    }

    func showFit(_ frame: ScreenFrame) {
        guard frame.cols > 0, bounds.width > 0 else { return }
        let columns = fitColumns(macColumns: frame.cols)
        let layout = PhoneLayout(frame, columns: columns)
        fit.layout = layout
        fit.cols = columns
        fit.laidOutSize = bounds.size
        if fit.following || fit.ratio == nil { fit.ratio = layout.ratio }
        fit.placement = layout.placement(ratio: fit.ratio ?? 1)

        let height = fit.metrics.height
        settingOffset = true
        defer { settingOffset = false }
        var contentHeight = CGFloat(fit.placement.totalRows) * height
        if let screenTop = layout.screenTop {
            // Room below the end to keep the screen's top row at the top
            // of the view (a short screen, after `clear`).
            contentHeight = max(contentHeight, CGFloat(fit.placement.rowsAbove + screenTop) * height + readableHeight)
        }
        contentSize = CGSize(width: bounds.width, height: contentHeight)
        var y = maxOffsetY
        if !fit.following {
            let anchored = CGFloat(fit.placement.rowsAbove + layout.anchor + fit.sub) * height + fit.frac
                - contentInset.top
            if anchored < maxOffsetY - height / 2 {
                y = max(minOffsetY, anchored)
            } else {
                // Scrolled back down to the end (the content shrank, or
                // the place reached it): follow again.
                fit.following = true
                refresh = true
            }
        }
        if contentOffset.y != y || contentOffset.x != 0 { contentOffset = CGPoint(x: 0, y: y) }
        drawFit()
        requestFitOverscan()
    }

    /// The rows around the visible part onto the canvas: a screen's worth
    /// with half a screen above and below, so a drag between frames
    /// doesn't run off the canvas.
    private func drawFit(onlyIfUncovered: Bool = false) {
        guard let layout = fit.layout else { return }
        let height = fit.metrics.height
        let visible = CGRect(origin: contentOffset, size: bounds.size)
        if onlyIfUncovered, canvas.frame.minY <= visible.minY, canvas.frame.maxY >= min(visible.maxY, contentSize.height) {
            return
        }
        let rows = visibleRows(of: height)
        let top = Int(floor(contentOffset.y / height)) - fit.placement.rowsAbove
        let margin = rows / 2 + 2
        let lower = max(0, min(top - margin, layout.frame.rows.count))
        var part = layout.slice(from: lower, to: top + rows + margin)
        // The canvas redraws everything when this changes: rows that
        // moved on screen.
        part.scrollbar.offset = fit.placement.rowsAbove + lower
        canvas.frame = CGRect(x: FitState.inset, y: CGFloat(fit.placement.rowsAbove + lower) * height,
                              width: CGFloat(fit.cols) * fit.metrics.width, height: CGFloat(part.rows.count) * height)
        canvas.show(part, metrics: fit.metrics)
    }

    /// How much the next capture needs, to cover the visible part from the
    /// start of its first line with room to scroll.
    private func requestFitOverscan() {
        guard let layout = fit.layout else { return }
        let height = fit.metrics.height
        let rows = visibleRows(of: height)
        let top = Int(floor(contentOffset.y / height)) - fit.placement.rowsAbove
        let margin = rows / 2 + 2
        let above = layout.overscanAbove(covering: top - margin, margin: 4, current: fit.overscanAbove,
                                         limit: FitState.overscanLimit)
        var below = fit.overscanBelow
        if !fit.following {
            below = layout.overscanBelow(reaching: top + rows + margin, margin: 4, current: fit.overscanBelow,
                                         viewportRows: layout.frame.scrollbar.length, limit: FitState.overscanLimit)
        }
        if above != fit.overscanAbove || below != fit.overscanBelow {
            fit.overscanAbove = above
            fit.overscanBelow = below
            refresh = true
        }
    }

    func layoutFitSubviews() {
        // A new size (rotation, the keyboard): new columns, more or fewer
        // rows on screen.
        if bounds.size != fit.laidOutSize {
            refresh = true
            return
        }
        if fit.following, !isTracking, !isDecelerating, contentOffset.y != maxOffsetY {
            settingOffset = true
            contentOffset = CGPoint(x: 0, y: maxOffsetY)
            settingOffset = false
            drawFit(onlyIfUncovered: true)
        }
    }

    func fitDidScroll() {
        guard let layout = fit.layout else { return }
        let height = fit.metrics.height
        guard height > 0 else { return }
        fit.following = contentOffset.y >= maxOffsetY - height / 2
        if fit.following {
            refresh = true
        } else {
            let position = max(0, readableTop) / height
            let row = Int(floor(position)) - fit.placement.rowsAbove
            fit.frac = max(0, readableTop) - floor(position) * height
            let bar = layout.frame.scrollbar
            // The lowest row a viewport stays pinned at: one at the very
            // bottom would follow the output.
            let highest = max(0, bar.total - bar.length - 1)
            if let anchor = layout.anchor(forRow: row, highest: highest) {
                fit.sub = anchor.sub
                if anchor.sourceRow != bar.offset {
                    fit.wantedRow = anchor.sourceRow
                    refresh = true
                }
            } else {
                // Beyond the capture (a fling, the scroll indicator): the
                // estimate's source row; the next frame puts it in place.
                let estimate = Int(floor(position) / max(fit.ratio ?? 1, 0.01))
                fit.wantedRow = max(0, min(estimate, highest))
                fit.sub = 0
                fit.frac = 0
                refresh = true
            }
        }
        drawFit(onlyIfUncovered: true)
    }

    func fitPinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            fit.pinchStartSize = fit.metrics.size
        case .changed:
            guard let start = fit.pinchStartSize else { return }
            setFitFontSize(start * pinch.scale)
        default:
            fit.pinchStartSize = nil
            UserDefaults.standard.set(Double(fit.metrics.size), forKey: FitState.fontSizeKey)
        }
    }

    /// Text size in the fit layout (the pinch and automation come here).
    /// Scrolled up, the line at the top stays at the top.
    func setFitFontSize(_ size: CGFloat) {
        let size = min(max(size.rounded(), FitState.fontSizes.lowerBound), FitState.fontSizes.upperBound)
        guard size != fit.metrics.size else { return }
        if !fit.following, let layout = fit.layout, fit.metrics.height > 0 {
            let row = Int(floor(readableTop / fit.metrics.height)) - fit.placement.rowsAbove
            let bar = layout.frame.scrollbar
            if let anchor = layout.anchor(forRow: row, highest: max(0, bar.total - bar.length - 1)) {
                fit.wantedRow = anchor.sourceRow
            }
            fit.sub = 0
            fit.frac = 0
        }
        fit.metrics = CellMetrics(size: size)
        refresh = true
    }
}
