import AppKit
import UniformTypeIdentifiers

/// Opening a file with a specific application, shared by the terminal's
/// link menu and the file browser.
@MainActor
enum OpenWith {
    /// The standard "choose an application" panel; nil when cancelled.
    static func chooseApplication(toOpen url: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose an application to open \(url.lastPathComponent)"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func open(_ url: URL, with app: URL) {
        NSWorkspace.shared.open(
            [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
