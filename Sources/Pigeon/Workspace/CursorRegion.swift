import AppKit
import SwiftUI

/// Shows `cursor` while the pointer is over the modified view, through an
/// AppKit cursor rect. The window owns cursor rects, so unlike
/// NSCursor.push/pop on hover there is no stack to unbalance: a view
/// removed mid-hover, or a drag that leaves the region, can't leave the
/// wrong cursor stuck.
struct CursorRegion: NSViewRepresentable {
    let cursor: NSCursor

    func makeNSView(context: Context) -> CursorRegionView {
        CursorRegionView(cursor: cursor)
    }

    func updateNSView(_ view: CursorRegionView, context: Context) {
        guard view.cursor !== cursor else { return }
        view.cursor = cursor
        view.window?.invalidateCursorRects(for: view)
    }

    final class CursorRegionView: NSView {
        var cursor: NSCursor

        init(cursor: NSCursor) {
            self.cursor = cursor
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: cursor)
        }

        // Only the cursor: clicks and drags go to the SwiftUI view below.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension View {
    /// Show `cursor` while the pointer is over this view.
    func cursor(_ cursor: NSCursor) -> some View {
        overlay(CursorRegion(cursor: cursor))
    }
}
