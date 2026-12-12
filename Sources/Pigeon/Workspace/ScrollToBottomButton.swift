import AppKit
import SwiftUI

/// Floating "scroll to bottom" pill over a tab's terminal: appears
/// whenever the viewport isn't at the live bottom (user scrolled up, or
/// a message-history jump landed mid-scrollback), disappears at the
/// bottom. Clicking scrolls back down. One instance per tab, overlaid
/// on the terminal area. Driven by the kernel's scrollbar reports — no
/// polling.
struct ScrollToBottomButton: View {
    @ObservedObject var tab: TerminalTab
    @State private var visible = false

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if visible {
                Button {
                    tab.surfaceView.scrollToBottom()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.down.2")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Jump to latest")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.primary.opacity(0.7))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Scroll to bottom")
                .transition(.opacity)
            }
            Color.clear.frame(height: 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(visible)
        .onReceive(tab.surfaceView.$scrollbar) { scrollbar in
            let show = !(scrollbar?.isAtBottom ?? true)
            if show != visible { visible = show }
        }
        .animation(.easeOut(duration: 0.15), value: visible)
    }
}
