import PigeonLink
import UIKit

/// The key names the Mac's remote input understands (`Link.Key`): a US
/// layout's unshifted characters plus Shift, and named keys.
enum RemoteKeys {
    /// US layout shifted characters → the key that types them.
    private static let unshifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
        "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";",
        "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]
    private static let plain = Set("abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./`")

    /// The key (and whether Shift) that types `character`, if one does.
    static func key(for character: Character) -> (name: String, shift: Bool)? {
        if character == " " { return ("space", false) }
        if plain.contains(character) { return (String(character), false) }
        if character.isUppercase, let lower = character.lowercased().first, plain.contains(lower) {
            return (String(lower), true)
        }
        if let base = unshifted[character] { return (String(base), true) }
        return nil
    }

    /// A hardware key press to send as a key, or nil to let it type text
    /// (or go to iOS, for ⌘).
    static func hardware(_ key: UIKey) -> (String, Link.Key.Mods)? {
        if key.modifierFlags.contains(.command) { return nil }
        var mods: Link.Key.Mods = []
        if key.modifierFlags.contains(.shift) { mods.insert(.shift) }
        if key.modifierFlags.contains(.control) { mods.insert(.ctrl) }
        if key.modifierFlags.contains(.alternate) { mods.insert(.alt) }

        if let name = named[key.keyCode] { return (name, mods) }
        // Control-Space switches the input source (to and from pinyin):
        // iOS's, as on the Mac the layout-switching keys are the input
        // method's.
        if mods == [.ctrl], key.charactersIgnoringModifiers == " " { return nil }
        // Control/Option chords on character keys; plain typing goes
        // through insertText so input methods and layouts work.
        guard mods.contains(.ctrl) || mods.contains(.alt),
              let character = key.charactersIgnoringModifiers.first,
              let typed = Self.key(for: character)
        else { return nil }
        return (typed.name, typed.shift ? mods.union(.shift) : mods)
    }

    private static let named: [UIKeyboardHIDUsage: String] = [
        .keyboardEscape: "escape",
        .keyboardUpArrow: "up", .keyboardDownArrow: "down",
        .keyboardLeftArrow: "left", .keyboardRightArrow: "right",
        .keyboardHome: "home", .keyboardEnd: "end",
        .keyboardPageUp: "pageup", .keyboardPageDown: "pagedown",
        .keyboardDeleteForward: "delete", .keyboardInsert: "insert",
        .keyboardTab: "tab",
        .keyboardF1: "f1", .keyboardF2: "f2", .keyboardF3: "f3", .keyboardF4: "f4",
        .keyboardF5: "f5", .keyboardF6: "f6", .keyboardF7: "f7", .keyboardF8: "f8",
        .keyboardF9: "f9", .keyboardF10: "f10", .keyboardF11: "f11", .keyboardF12: "f12",
    ]
}
