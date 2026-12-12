import AppKit
import Combine
import GhosttyKit
import SwiftUI

/// GUI-managed subset of the kernel (ghostty) configuration.
///
/// Values are persisted as a marked block appended to
/// ~/.config/pigeon/config. The block sits at the end of the file, so its
/// values win over anything hand-written above it (ghostty semantics:
/// last value wins). Everything outside the block is left untouched for
/// hand editing.
///
/// The block is rewritten only when the user changes a setting here.
/// Loading the current values (when the Settings window opens) must not
/// write: it would pin hand-edited values into the block, where they then
/// silently override every later hand edit.
@MainActor
final class KernelSettings: ObservableObject {
    static let shared = KernelSettings()

    enum CursorStyle: String, CaseIterable, Identifiable {
        case block
        case bar
        case underline
        case blockHollow = "block_hollow"
        var id: String { rawValue }

        var label: String {
            switch self {
            case .block: return "Block"
            case .bar: return "Bar"
            case .underline: return "Underline"
            case .blockHollow: return "Hollow Block"
            }
        }
    }

    /// Empty string = system default font. Persisted in defaults because
    /// repeatable config keys can't be read back through ghostty_config_get.
    @Published var fontFamily: String = "" {
        didSet {
            UserDefaults.standard.set(fontFamily, forKey: "kernelFontFamily")
            settingChanged(fontFamily != oldValue)
        }
    }
    @Published var fontSize: Double = 13 {
        didSet { settingChanged(fontSize != oldValue) }
    }
    /// TerminalTheme id; nil = whatever the config file says.
    @Published var themeID: String? {
        didSet {
            UserDefaults.standard.set(themeID, forKey: "kernelThemeID")
            settingChanged(themeID != oldValue)
        }
    }
    /// When on, the terminal theme follows the system appearance using
    /// the light/dark theme pair below instead of the single themeID.
    @Published var autoTheme: Bool {
        didSet {
            UserDefaults.standard.set(autoTheme, forKey: "kernelThemeAuto")
            settingChanged(autoTheme != oldValue)
        }
    }
    @Published var lightThemeID: String? {
        didSet {
            UserDefaults.standard.set(lightThemeID, forKey: "kernelLightThemeID")
            settingChanged(lightThemeID != oldValue)
        }
    }
    @Published var darkThemeID: String? {
        didSet {
            UserDefaults.standard.set(darkThemeID, forKey: "kernelDarkThemeID")
            settingChanged(darkThemeID != oldValue)
        }
    }
    @Published var cursorStyle: CursorStyle = .block {
        didSet { settingChanged(cursorStyle != oldValue) }
    }
    @Published var backgroundOpacity: Double = 1.0 {
        didSet { settingChanged(backgroundOpacity != oldValue) }
    }

    /// Why the last write of the managed block failed; nil once one
    /// succeeds. Shown in the Terminal settings tab.
    @Published private(set) var writeError: String?

    /// Set while values are restored (from defaults at init, from the
    /// config when Settings opens): those assignments are not user
    /// changes and must not rewrite the block. Needed in init too: once
    /// every stored property has a value, later assignments there run
    /// the full setter, didSet included.
    private var isRestoring = false

    /// Monospace font families installed on this machine.
    static let monospaceFamilies: [String] = {
        let manager = NSFontManager.shared
        let names = manager.availableFontNames(with: .fixedPitchFontMask) ?? []
        var families: Set<String> = []
        for name in names {
            if let family = NSFont(name: name, size: 12)?.familyName,
               !family.hasPrefix(".") {
                families.insert(family)
            }
        }
        return families.sorted()
    }()

    private static let beginMarker = "# >>> pigeon-settings — managed by the Settings window; edits inside this block will be overwritten"
    private static let endMarker = "# <<< pigeon-settings"

    private var applyTask: Task<Void, Never>?

    private init() {
        isRestoring = true
        themeID = UserDefaults.standard.string(forKey: "kernelThemeID")
        autoTheme = UserDefaults.standard.bool(forKey: "kernelThemeAuto")
        lightThemeID = UserDefaults.standard.string(forKey: "kernelLightThemeID")
            ?? "github-light"
        darkThemeID = UserDefaults.standard.string(forKey: "kernelDarkThemeID")
            ?? UserDefaults.standard.string(forKey: "kernelThemeID")
            ?? "one-dark"
        fontFamily = UserDefaults.standard.string(forKey: "kernelFontFamily") ?? ""
        isRestoring = false
        loadFromConfig()
    }

    /// The theme the managed block should paint right now: the
    /// appearance-matched slot in auto mode, the single selection
    /// otherwise. nil = leave colors to the config file.
    var effectiveThemeID: String? {
        guard autoTheme else { return themeID }
        let dark = NSApp.effectiveAppearance
            .bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? darkThemeID : lightThemeID
    }

    /// Called when the system (or the in-app override) appearance flips:
    /// in auto mode the managed block's palette must be rewritten.
    func systemAppearanceChanged() {
        guard autoTheme else { return }
        apply()
    }

    /// Read current effective values from the loaded ghostty config.
    /// (font-family is a repeatable key that config_get can't return;
    /// the GUI selection persists in defaults instead.)
    func loadFromConfig() {
        guard let config = Ghostty.App.shared.config else { return }
        isRestoring = true
        defer { isRestoring = false }

        var size: Float = 13
        if key("font-size", into: &size, config: config), Double(size) != fontSize {
            fontSize = Double(size)
        }

        var style: UnsafePointer<CChar>? = nil
        if key("cursor-style", into: &style, config: config), let style,
           let parsed = CursorStyle(rawValue: String(cString: style)), parsed != cursorStyle {
            cursorStyle = parsed
        }

        var opacity: Double = 1
        if key("background-opacity", into: &opacity, config: config), opacity != backgroundOpacity {
            backgroundOpacity = opacity
        }
    }

    private func key<T>(_ name: String, into value: inout T, config: ghostty_config_t) -> Bool {
        withUnsafeMutablePointer(to: &value) { ptr in
            ghostty_config_get(config, ptr, name, UInt(name.utf8.count))
        }
    }

    /// didSet fires on every assignment, including SwiftUI bindings
    /// writing back the value they already hold; only a real change by
    /// the user rewrites the block.
    private func settingChanged(_ changed: Bool) {
        guard changed, !isRestoring else { return }
        scheduleApply()
    }

    /// Debounced write + live reload (sliders fire continuously).
    func scheduleApply() {
        applyTask?.cancel()
        applyTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self.apply()
        }
    }

    /// Rewrite the managed block and push the config to live surfaces.
    func apply() {
        applyTask?.cancel()
        var lines = ["", Self.beginMarker]
        if !fontFamily.trimmingCharacters(in: .whitespaces).isEmpty {
            // font-family is a repeatable key (fallback list); an empty
            // value resets the list so the chosen family actually leads
            // instead of being appended as a fallback.
            lines.append("font-family = ")
            lines.append("font-family = \(fontFamily)")
        }
        lines.append("font-size = \(formatNumber(fontSize))")
        lines.append("cursor-style = \(cursorStyle.rawValue)")
        lines.append("background-opacity = \(formatNumber(backgroundOpacity))")
        if let theme = TerminalTheme.theme(id: effectiveThemeID) {
            lines.append("background = \(theme.background)")
            lines.append("foreground = \(theme.foreground)")
            for (index, color) in theme.palette.enumerated() {
                lines.append("palette = \(index)=#\(color)")
            }
        }
        lines.append(Self.endMarker)

        let url = Ghostty.ConfigStore.configFileURL
        Ghostty.ConfigStore.prepare()
        do {
            // An unreadable config is an error, not an empty file:
            // rewriting it would leave only the managed block.
            var contents = try UserFiles.readTextIfPresent(url) ?? ""
            contents = Self.strippingManagedBlock(from: contents)
            contents += lines.joined(separator: "\n") + "\n"
            try UserFiles.write(Data(contents.utf8), to: url)
            writeError = nil
        } catch {
            Ghostty.logger.error("failed to write config: \(error.localizedDescription, privacy: .public)")
            writeError = "Settings weren't saved: \(error.localizedDescription)"
            return
        }
        Ghostty.App.shared.reloadConfig()
    }

    static func strippingManagedBlock(from contents: String) -> String {
        var result: [String] = []
        var inBlock = false
        for line in contents.components(separatedBy: "\n") {
            if line == beginMarker { inBlock = true; continue }
            if line == endMarker { inBlock = false; continue }
            if !inBlock { result.append(line) }
        }
        // Trim trailing blank lines so repeated writes stay stable.
        while result.last?.isEmpty == true { result.removeLast() }
        return result.joined(separator: "\n") + (result.isEmpty ? "" : "\n")
    }

    private func formatNumber(_ value: Double) -> String {
        value == value.rounded()
            ? String(Int(value))
            : String(format: "%.2f", value)
    }
}
