import AppKit
import GhosttyKit

extension Ghostty {
    /// User confirmation for clipboard access the kernel flagged as
    /// sensitive: OSC 52 reads/writes and pastes containing control
    /// characters (paste protection). The kernel only asks when the
    /// clipboard-read / clipboard-write / clipboard-paste-protection
    /// config says so; our job is just the dialog.
    @MainActor
    enum ClipboardConfirmation {
        /// Show the confirmation, sheet-attached when the surface has a
        /// window. Calls `completion` with the user's decision exactly once.
        static func present(
            on window: NSWindow?,
            contents: String,
            request: ghostty_clipboard_request_e,
            completion: @escaping (Bool) -> Void
        ) {
            let alert = NSAlert()
            alert.alertStyle = .warning

            let confirmTitle: String
            switch request {
            case GHOSTTY_CLIPBOARD_REQUEST_PASTE:
                alert.messageText = "Potentially Unsafe Paste"
                alert.informativeText =
                    "The text being pasted contains control characters that "
                    + "the terminal could interpret as commands."
                confirmTitle = "Paste Anyway"
            case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ:
                alert.messageText = "Allow Clipboard Read?"
                alert.informativeText =
                    "A program running in the terminal wants to read the "
                    + "contents of your clipboard."
                confirmTitle = "Allow"
            case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE:
                alert.messageText = "Allow Clipboard Write?"
                alert.informativeText =
                    "A program running in the terminal wants to replace the "
                    + "contents of your clipboard."
                confirmTitle = "Allow"
            default:
                alert.messageText = "Allow Clipboard Access?"
                alert.informativeText =
                    "A program running in the terminal wants to access your clipboard."
                confirmTitle = "Allow"
            }

            let shown = visibleControls(contents)
            alert.informativeText += "\n\n\(contents.count) characters, shown in full below "
                + "(scroll to the end). Control characters are shown as symbols (␛ is Escape)."
            alert.accessoryView = previewView(for: shown)
            alert.addButton(withTitle: confirmTitle)
            alert.addButton(withTitle: "Cancel")

            if let window {
                alert.beginSheetModal(for: window) { response in
                    completion(response == .alertFirstButtonReturn)
                }
            } else {
                completion(alert.runModal() == .alertFirstButtonReturn)
            }
        }

        /// The whole text, never cut: what is approved is what gets pasted
        /// or written, and a dangerous tail must not hide past a cutoff.
        /// The controls that triggered the warning are made visible —
        /// shown raw they'd be invisible (or reflow the preview) — as
        /// Control Pictures (␛ ␍ ␈ …); C1, DEL and invisible format
        /// characters (bidi overrides, zero-width) as \u{XXXX}.
        static func visibleControls(_ text: String) -> String {
            var out = ""
            out.unicodeScalars.reserveCapacity(text.unicodeScalars.count)
            for scalar in text.unicodeScalars {
                let value = scalar.value
                if scalar == "\n" || scalar == "\t" {
                    out.unicodeScalars.append(scalar)
                } else if value < 0x20 {
                    out.unicodeScalars.append(Unicode.Scalar(0x2400 + value)!)
                } else if value == 0x7F {
                    out.unicodeScalars.append("␡")
                } else if (0x80...0x9F).contains(value)
                            || scalar.properties.generalCategory == .format
                            || scalar.properties.generalCategory == .lineSeparator
                            || scalar.properties.generalCategory == .paragraphSeparator {
                    out += String(format: "\\u{%04X}", value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
            return out
        }

        /// A read-only, scrollable, wrapping view of the text.
        private static func previewView(for text: String) -> NSView {
            let size = NSSize(width: 460, height: 180)
            let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.drawsBackground = true

            let textView = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
            textView.minSize = NSSize(width: 0, height: scroll.contentSize.height)
            textView.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
            textView.isEditable = false
            textView.isSelectable = true
            textView.font = .monospacedSystemFont(
                ofSize: NSFont.smallSystemFontSize, weight: .regular)
            textView.textContainerInset = NSSize(width: 4, height: 4)
            textView.string = text

            scroll.documentView = textView
            return scroll
        }
    }
}
