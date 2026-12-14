import AppKit
import Carbon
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
    /// integration), and the PIGEON_* variables would point this
    /// instance's shells at the other instance's agent server wherever a
    /// surface didn't set its own (and carry the other instance's Codex
    /// setting). Every one of these is set per surface by libghostty or
    /// SurfaceView; none may be inherited.
    private static func detachFromLaunchingTerminal() {
        for name in [
            "GHOSTTY_RESOURCES_DIR", "GHOSTTY_BIN_DIR", "GHOSTTY_SURFACE_ID", "TERMINFO",
            "PIGEON_AGENT_PORT", "PIGEON_AGENT_TOKEN", "PIGEON_SURFACE_ID",
            "PIGEON_CODEX_NO_DAEMON",
        ] {
            unsetenv(name)
        }
    }

    /// The kernel's scroll position (GHOSTTY_ACTION_SCROLLBAR), in rows:
    /// `total` rows in the screen (scrollback + active area), the
    /// viewport starting at row `offset` and `length` rows tall.
    struct Scrollbar: Equatable {
        var total: UInt64
        var offset: UInt64
        var length: UInt64

        var isAtBottom: Bool { offset + length >= total }
    }

    /// Which tabs a close_tab keybinding asks to close, relative to the
    /// tab whose surface fired it (close_tab, close_tab:other,
    /// close_tab:right).
    enum CloseTabScope: String {
        case this, others, right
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

    /// The AppKit modifier flags a libghostty mods bitmask stands for
    /// (only the four that affect text translation).
    static func eventModifierFlags(_ mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { flags.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { flags.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { flags.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { flags.insert(.command) }
        return flags
    }

    /// `text` as the text of a key event, or nil when it is empty or
    /// starts with an ASCII control character: libghostty encodes those
    /// itself from the physical key and mods (so protocols like Kitty's
    /// keyboard protocol still see which key it was).
    static func keyEventText(_ text: String) -> String? {
        guard let first = text.unicodeScalars.first else { return nil }
        if first.value < 0x20 || first.value == 0x7F { return nil }
        return text
    }

    /// Whether `text` is a single C0 control character arriving while an
    /// input method is composing: it belongs to the IME (e.g. ctrl+h
    /// cancelling a Japanese compose), not the terminal.
    static func isComposingControlInput(_ text: String?, composing: Bool) -> Bool {
        guard composing, let text else { return false }
        let scalars = text.unicodeScalars
        guard let scalar = scalars.first,
              scalars.index(after: scalars.startIndex) == scalars.endIndex else { return false }
        return scalar.value < 0x20
    }

    /// The current keyboard input source's ID. An input method that
    /// switches layouts on a key (e.g. a Caps Lock language toggle)
    /// changes it during interpretKeyEvents; that key isn't terminal input.
    static var keyboardLayoutID: String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String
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
    /// `translationMods` are the modifiers actually used to produce the
    /// text when they differ from the event's (e.g. option with
    /// macos-option-as-alt), so consumed_mods don't claim option.
    func ghosttyKeyEvent(
        _ action: ghostty_input_action_e,
        translationMods: NSEvent.ModifierFlags? = nil
    ) -> ghostty_input_key_s {
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(keyCode)
        key.text = nil
        key.composing = false
        key.mods = Ghostty.mods(modifierFlags)

        // macOS gives us no direct way to know which modifiers were consumed
        // to produce the text. Heuristic used by Ghostty itself: control and
        // command never contribute to text translation, everything else did.
        key.consumed_mods = Ghostty.mods(
            (translationMods ?? modifierFlags).subtracting([.control, .command]))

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

    /// The text this key event carries to libghostty. A lone control
    /// character becomes the character without control (the kernel's
    /// encoder applies control itself), and function keys, which AppKit
    /// reports as private-use codepoints, carry no text.
    var ghosttyCharacters: String? {
        guard let characters else { return nil }
        if characters.count == 1, let scalar = characters.unicodeScalars.first {
            if scalar.value < 0x20 {
                return self.characters(byApplyingModifiers: modifierFlags.subtracting(.control))
            }
            if (0xF700...0xF8FF).contains(scalar.value) { return nil }
        }
        return characters
    }
}
