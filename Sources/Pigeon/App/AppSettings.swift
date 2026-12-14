import AppKit
import Combine
import SwiftUI

/// User preferences, persisted in UserDefaults. Terminal colors and fonts
/// stay in the ghostty config file; this covers Pigeon's own chrome.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    enum LabelStyle: String, CaseIterable, Identifiable {
        case folderName
        case fullPath
        var id: String { rawValue }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system
        case light
        case dark
        var id: String { rawValue }
    }

    /// How tab labels render the working directory.
    @Published var labelStyle: LabelStyle {
        didSet { defaults.set(labelStyle.rawValue, forKey: "labelStyle") }
    }

    /// Name tabs with an AI summary of what the user is asking a coding
    /// agent to do, refreshed once per submitted prompt (and only when
    /// the task changed, if a decision model is configured) — see
    /// TabTitleSummarizer. The right-click "Summarize Title" action works
    /// regardless.
    @Published var aiTabTitles: Bool {
        didSet { defaults.set(aiTabTitles, forKey: "aiTabTitles") }
    }

    /// Group tabs by working directory automatically: cd into a folder
    /// joins (or creates) that folder's group (TabManager.autoGroup).
    @Published var autoGroupByFolder: Bool {
        didSet { defaults.set(autoGroupByFolder, forKey: "autoGroupByFolder") }
    }

    /// Run Codex's interactive sessions in Pigeon tabs without its shared
    /// background server (the shell integration adds --no-daemon; new tabs
    /// only — it travels in the shell's environment). The server runs
    /// hooks with the environment of whichever terminal started it, so
    /// with it Pigeon never sees which tab Codex works in.
    @Published var codexWithoutDaemon: Bool {
        didSet { defaults.set(codexWithoutDaemon, forKey: "codexWithoutDaemon") }
    }

    /// OpenMoji category new tabs draw random icons from; nil = all.
    @Published var iconCategory: String? {
        didSet { defaults.set(iconCategory, forKey: "iconCategory") }
    }

    /// Window appearance override.
    @Published var appearance: Appearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: "appearance")
            applyAppearance()
        }
    }

    /// Accent color hex (e.g. "#4C8DFF"); nil = neutral, derived from the
    /// terminal foreground color.
    @Published var accentHex: String? {
        didSet { defaults.set(accentHex, forKey: "accentHex") }
    }

    var accentColor: Color? {
        accentHex.flatMap { Color(hex: $0) }
    }

    private let defaults = UserDefaults.standard

    private init() {
        labelStyle = LabelStyle(rawValue: defaults.string(forKey: "labelStyle") ?? "") ?? .folderName
        // Both default on: distinct from bool(forKey:), which defaults
        // to false.
        aiTabTitles = defaults.object(forKey: "aiTabTitles") as? Bool ?? true
        autoGroupByFolder = defaults.object(forKey: "autoGroupByFolder") as? Bool ?? true
        codexWithoutDaemon = defaults.object(forKey: "codexWithoutDaemon") as? Bool ?? true
        iconCategory = defaults.string(forKey: "iconCategory")
        appearance = Appearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
        accentHex = defaults.string(forKey: "accentHex")
    }

    /// Push the appearance override to AppKit. Ghostty configs that use
    /// light/dark theme variants follow this too.
    func applyAppearance() {
        switch appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

extension Color {
    /// "#RRGGBB" (leading # optional).
    init?(hex: String) {
        var value = hex.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, let rgb = UInt32(value, radix: 16) else { return nil }
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255)
    }
}
