import AppKit
import SwiftUI

/// Secure field for an API key stored in credentials.json. Saving
/// rewrites that file, so it happens once the user pauses typing (or
/// presses Return, leaves the field's section, or quits) — not on every
/// keystroke.
struct APIKeyField: View {
    let title: String
    @Binding var text: String
    /// The stored key.
    let load: () -> String
    /// Store a key (the owner trims and validates it).
    let save: (String) -> Void
    /// After a save that changed the stored key to a non-empty one.
    let onKeyChanged: () -> Void

    @State private var saveTask: Task<Void, Never>?

    private static let pause: TimeInterval = 0.6

    var body: some View {
        SecureField(title, text: $text,
                    prompt: Text("Stored in \(AppVariant.configDirectoryDisplayPath)"))
            .onSubmit(flush)
            .onChange(of: text) { _ in scheduleSave() }
            .onDisappear(perform: flush)
            .onReceive(NotificationCenter.default.publisher(
                for: NSApplication.willTerminateNotification)) { _ in flush() }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.pause * 1_000_000_000))
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    /// Save now if the field differs from what is stored. Filling the
    /// field from storage (onAppear) is therefore never a write.
    private func flush() {
        saveTask?.cancel()
        saveTask = nil
        let stored = load()
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != stored else { return }
        save(text)
        let saved = load()
        if saved != stored, !saved.isEmpty { onKeyChanged() }
    }
}
