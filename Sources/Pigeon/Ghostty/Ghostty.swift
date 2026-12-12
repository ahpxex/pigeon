import AppKit
import GhosttyKit
import os

/// Namespace for everything that talks to libghostty.
enum Ghostty {
    static let logger = Logger(subsystem: "dev.ahpx.pigeon", category: "ghostty")

    /// One-time global initialization of libghostty. Must complete
    /// successfully before any other libghostty API is used.
    static let initialized: Bool = {
        detachFromLaunchingTerminal()
        return ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == GHOSTTY_SUCCESS
    }()

    /// Started with `open` from a terminal, the app inherits that terminal
    /// session's environment — and from a Pigeon or Ghostty tab, that
    /// includes variables naming *that* app: libghostty takes
    /// GHOSTTY_RESOURCES_DIR over the bundle it runs from (a dev build
    /// started from the installed Pigeon loaded the installed shell
    /// integration), and the PIGEON_* trio would point this instance's
    /// shells at the other instance's agent server wherever a surface
    /// didn't set its own. Every one of these is set per surface by
    /// libghostty or SurfaceView; none may be inherited.
    private static func detachFromLaunchingTerminal() {
        for name in [
            "GHOSTTY_RESOURCES_DIR", "GHOSTTY_BIN_DIR", "GHOSTTY_SURFACE_ID", "TERMINFO",
            "PIGEON_AGENT_PORT", "PIGEON_AGENT_TOKEN", "PIGEON_SURFACE_ID",
        ] {
            unsetenv(name)
        }
    }

    /// Translate AppKit modifier flags to the libghostty mods bitmask.
    static func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var mods: UInt32 = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }

        // Sided input. libghostty only needs to know when the right-side
        // variant is pressed (e.g. for "right-option-key" configs).
        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { mods |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { mods |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { mods |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { mods |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }

        return ghostty_input_mods_e(mods)
    }

    /// Cells occupied by one grapheme cluster in the terminal grid: wide
    /// (CJK, most emoji) = 2, everything else = 1. Mirrors the kernel's
    /// wcwidth-based layout closely enough to map dumped row text back to
    /// cell columns (search highlights, the token under a click).
    static func cellWidth(_ ch: Character) -> Int {
        _ = utf8Locale
        guard let scalar = ch.unicodeScalars.first else { return 1 }
        return wcwidth(Int32(bitPattern: scalar.value)) == 2 ? 2 : 1
    }

    /// GUI processes start in the C locale, where wcwidth reports CJK
    /// as narrow; force a UTF-8 ctype locale once (same as Ghostty's
    /// standalone ensureLocale) so widths match the terminal grid.
    private static let utf8Locale: Void = {
        _ = setlocale(LC_CTYPE, "UTF-8")
    }()
}

extension NSEvent {
    /// Build a libghostty key event from this NSEvent. The `text` and
    /// `composing` fields are left unset: text has C-string lifetime
    /// requirements so the caller must set it within a `withCString` scope.
    func ghosttyKeyEvent(_ action: ghostty_input_action_e) -> ghostty_input_key_s {
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(keyCode)
        key.text = nil
        key.composing = false
        key.mods = Ghostty.mods(modifierFlags)

        // macOS gives us no direct way to know which modifiers were consumed
        // to produce the text. Heuristic used by Ghostty itself: control and
        // command never contribute to text translation, everything else did.
        key.consumed_mods = Ghostty.mods(modifierFlags.subtracting([.control, .command]))

        // The unshifted codepoint is the character with no modifiers applied.
        key.unshifted_codepoint = 0
        if type == .keyDown || type == .keyUp {
            if let chars = characters(byApplyingModifiers: []),
               let cp = chars.unicodeScalars.first {
                key.unshifted_codepoint = cp.value
            }
        }

        return key
    }
}
