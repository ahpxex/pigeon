import Carbon.HIToolbox
import Foundation
import GhosttyKit

/// Input from somewhere other than this Mac's keyboard (the phone), fed
/// through the same kernel paths real input takes:
///
/// - keys go to `ghostty_surface_key` with the macOS virtual key code a
///   real key would have, so the kernel encodes them for the terminal's
///   current modes (Kitty keyboard protocol, application cursor keys,
///   modifyOtherKeys) exactly as it would for this keyboard;
/// - typed text goes the way an input method's committed text does (typed,
///   not pasted: no bracketed-paste markers around every word);
/// - pasted text goes through the paste path.
///
/// ⌘ is never forwarded: on this Mac ⌘ combinations are app shortcuts
/// (⌘W closes the tab), and the phone has no business triggering those.
///
/// The phone's Alt is Meta. On a Mac, Option is Alt only where
/// `macos-option-as-alt` says so (otherwise macOS turns Option+key into
/// another character, and the kernel deliberately ignores Option), so a
/// remote Alt is sent as whichever Option side the kernel treats as Alt,
/// and the kernel encodes it for the terminal's modes. When neither side
/// is Alt on this Mac, Alt falls back to its traditional meaning: Escape
/// before the key.
extension Ghostty.SurfaceView {
    struct RemoteKey {
        var name: String
        var shift = false
        var ctrl = false
        var alt = false
    }

    /// Press and release one key. False when the name isn't a key.
    @discardableResult
    func pressRemoteKey(_ key: RemoteKey) -> Bool {
        guard let surface, let spec = Self.remoteKeySpec(key.name) else { return false }
        var mods: UInt32 = GHOSTTY_MODS_NONE.rawValue
        if key.shift { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if key.ctrl { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if key.alt {
            if let alt = kernelAltMods(surface) {
                mods |= alt
            } else {
                pressRemoteKey(RemoteKey(name: "escape"))
            }
        }

        var event = ghostty_input_key_s()
        event.keycode = spec.keyCode
        event.mods = ghostty_input_mods_e(rawValue: mods)
        event.consumed_mods = GHOSTTY_MODS_NONE
        event.unshifted_codepoint = spec.codepoint
        event.composing = false

        // The text AppKit would attach: the character itself for a plain,
        // shifted or Alt'd printable key (with Option as Alt, AppKit
        // translates without it); nothing when ctrl is held or for named
        // keys (the kernel encodes those from key + mods, as
        // Ghostty.keyEventText arranges for real events).
        var text: String?
        if spec.codepoint >= 0x20, !key.ctrl, let scalar = Unicode.Scalar(spec.codepoint) {
            let character = String(Character(scalar))
            text = key.shift ? (Self.shifted[character] ?? character.uppercased()) : character
        }

        event.action = GHOSTTY_ACTION_PRESS
        if let text {
            text.withCString { cString in
                event.text = cString
                _ = ghostty_surface_key(surface, event)
            }
        } else {
            event.text = nil
            _ = ghostty_surface_key(surface, event)
        }
        event.action = GHOSTTY_ACTION_RELEASE
        event.text = nil
        _ = ghostty_surface_key(surface, event)
        return true
    }

    /// The modifier bits of an Option key the kernel treats as Alt (left,
    /// else right), or nil when it treats neither as Alt.
    private func kernelAltMods(_ surface: ghostty_surface_t) -> UInt32? {
        let left = GHOSTTY_MODS_ALT.rawValue
        let right = GHOSTTY_MODS_ALT.rawValue | GHOSTTY_MODS_ALT_RIGHT.rawValue
        for candidate in [left, right] {
            // Translation mods drop Alt exactly when the kernel encodes it
            // as Alt rather than leaving it to macOS's text translation.
            let translated = ghostty_surface_key_translation_mods(surface, ghostty_input_mods_e(rawValue: candidate))
            if translated.rawValue & GHOSTTY_MODS_ALT.rawValue == 0 { return candidate }
        }
        return nil
    }

    /// Typed text, as an input method commits it. A newline (a phone
    /// keyboard's return key) becomes a Return press and a tab a Tab
    /// press; other control characters are dropped: keys like Escape or
    /// ctrl-C come as keys, so the terminal encodes them for its current
    /// modes, and raw control bytes in "typed" text would bypass that.
    func typeRemoteText(_ text: String) {
        var run = ""
        func flush() {
            if !run.isEmpty { sendCommittedText(GHOSTTY_ACTION_PRESS, text: run) }
            run = ""
        }
        for scalar in text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D:
                flush()
                pressRemoteKey(RemoteKey(name: "enter"))
            case 0x09:
                flush()
                pressRemoteKey(RemoteKey(name: "tab"))
            case 0x00...0x1F, 0x7F, 0x80...0x9F:
                continue
            default:
                run.unicodeScalars.append(scalar)
            }
        }
        flush()
    }

    /// Pasted text: bracketed paste when the program asked for it.
    /// Returns why it was refused: control characters other than newline
    /// and tab (the rule `pigeon send` follows), because ESC in pasted
    /// text could end the bracketed paste early and turn the rest into
    /// keystrokes. CRLF and lone CR line endings count as newlines.
    func pasteRemoteText(_ text: String) -> String? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if let control = normalized.unicodeScalars.first(where: { scalar in
            switch scalar.value {
            case 0x0A, 0x09: return false
            case 0x00..<0x20, 0x7F...0x9F: return true
            default: return false
            }
        }) {
            return "the pasted text contains a control character (U+\(String(format: "%04X", control.value)))"
        }
        sendText(normalized)
        return nil
    }

    private struct KeySpec {
        var keyCode: UInt32
        /// The unshifted character the key produces (0 for named keys).
        var codepoint: UInt32
    }

    private static func remoteKeySpec(_ name: String) -> KeySpec? {
        if let named = namedKeys[name.lowercased()] { return named }
        guard name.count == 1, let character = name.lowercased().first,
              let code = characterKeys[character],
              let scalar = character.unicodeScalars.first
        else { return nil }
        return KeySpec(keyCode: UInt32(code), codepoint: scalar.value)
    }

    private static let namedKeys: [String: KeySpec] = {
        var keys: [String: KeySpec] = [
            "enter": KeySpec(keyCode: UInt32(kVK_Return), codepoint: 0x0D),
            "return": KeySpec(keyCode: UInt32(kVK_Return), codepoint: 0x0D),
            "tab": KeySpec(keyCode: UInt32(kVK_Tab), codepoint: 0x09),
            "escape": KeySpec(keyCode: UInt32(kVK_Escape), codepoint: 0x1B),
            "backspace": KeySpec(keyCode: UInt32(kVK_Delete), codepoint: 0x7F),
            "delete": KeySpec(keyCode: UInt32(kVK_ForwardDelete), codepoint: 0),
            "space": KeySpec(keyCode: UInt32(kVK_Space), codepoint: 0x20),
            "up": KeySpec(keyCode: UInt32(kVK_UpArrow), codepoint: 0),
            "down": KeySpec(keyCode: UInt32(kVK_DownArrow), codepoint: 0),
            "left": KeySpec(keyCode: UInt32(kVK_LeftArrow), codepoint: 0),
            "right": KeySpec(keyCode: UInt32(kVK_RightArrow), codepoint: 0),
            "home": KeySpec(keyCode: UInt32(kVK_Home), codepoint: 0),
            "end": KeySpec(keyCode: UInt32(kVK_End), codepoint: 0),
            "pageup": KeySpec(keyCode: UInt32(kVK_PageUp), codepoint: 0),
            "pagedown": KeySpec(keyCode: UInt32(kVK_PageDown), codepoint: 0),
            "insert": KeySpec(keyCode: UInt32(kVK_Help), codepoint: 0),
        ]
        let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
                            kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        for (index, code) in functionKeys.enumerated() {
            keys["f\(index + 1)"] = KeySpec(keyCode: UInt32(code), codepoint: 0)
        }
        return keys
    }()

    /// US layout: the key that produces each unshifted character.
    private static let characterKeys: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon,
        "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        "`": kVK_ANSI_Grave,
    ]

    /// US layout shifted characters for the non-letter keys.
    private static let shifted: [String: String] = [
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*",
        "9": "(", "0": ")", "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|", ";": ":",
        "'": "\"", ",": "<", ".": ">", "/": "?", "`": "~",
    ]
}
