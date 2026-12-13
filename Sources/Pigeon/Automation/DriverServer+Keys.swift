import AppKit
import Carbon.HIToolbox

/// Driver route for app shortcuts (⌘F, ⌘G, ⌘K, …) pressed while the
/// terminal has focus. `/input/key cmd-x` hands the key straight to the
/// kernel, which is not what a real keypress does: AppKit first offers a
/// key equivalent to the key window's view hierarchy (where
/// `SurfaceView.performKeyEquivalent` decides between Pigeon and the
/// kernel's own bindings), and only if nothing there takes it to the main
/// menu. This route replays exactly that order with a synthesized event,
/// so routing bugs — a kernel default binding swallowing a menu shortcut —
/// show up without a real keyboard or the app being frontmost.
///
///   POST /input/shortcut  <- {"key": "f", "mods": ["cmd", "shift"]}
///                         -> {"handledBy": "window" | "menu" | "none",
///                             "posted": ["pigeonOpenGit", …]}
///
/// `posted` lists the Pigeon notifications the key sent while it was
/// being handled (the palette, file browser, Git sheet, history all open
/// that way), which says what the shortcut did without waiting on the
/// sheet's own lifecycle. ⌘F opens search directly; read GET /search.
///
/// The selected tab's surface is made first responder first, as it is
/// whenever the terminal has focus. Only a-z keys.
extension DriverServer {
    @MainActor
    func handleKeysRoute(_ request: LocalHTTP.Request, manager: TabManager) -> LocalHTTP.Response? {
        guard request.method == "POST", request.path == "/input/shortcut" else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let key = json["key"] as? String, key.count == 1,
              let keyCode = Self.letterKeyCodes[key.lowercased()]
        else { return LocalHTTP.Response(status: 400, error: "body must be {\"key\": \"a\"…\"z\", \"mods\": [...]}") }

        var flags: NSEvent.ModifierFlags = []
        for mod in json["mods"] as? [String] ?? [] {
            switch mod {
            case "cmd": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "ctrl": flags.insert(.control)
            case "option": flags.insert(.option)
            default: return LocalHTTP.Response(status: 400, error: "unknown modifier: \(mod)")
            }
        }
        guard let tab = manager.selectedTab, let window = tab.surfaceView.window else {
            return LocalHTTP.Response(status: 404, error: "no selected tab in a window")
        }
        window.makeFirstResponder(tab.surfaceView)

        let lower = key.lowercased()
        let characters = flags.contains(.shift) ? lower.uppercased() : lower
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode)
        else { return LocalHTTP.Response(status: 500, error: "could not build the key event") }

        var posted: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: nil, object: nil, queue: nil
        ) { note in
            if note.name.rawValue.hasPrefix("pigeon") { posted.append(note.name.rawValue) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let handledBy: String
        if window.performKeyEquivalent(with: event) {
            handledBy = "window"
        } else if NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            handledBy = "menu"
        } else {
            handledBy = "none"
        }
        return LocalHTTP.Response(json: ["handledBy": handledBy, "posted": posted])
    }

    private static let letterKeyCodes: [String: UInt16] = [
        "a": UInt16(kVK_ANSI_A), "b": UInt16(kVK_ANSI_B), "c": UInt16(kVK_ANSI_C),
        "d": UInt16(kVK_ANSI_D), "e": UInt16(kVK_ANSI_E), "f": UInt16(kVK_ANSI_F),
        "g": UInt16(kVK_ANSI_G), "h": UInt16(kVK_ANSI_H), "i": UInt16(kVK_ANSI_I),
        "j": UInt16(kVK_ANSI_J), "k": UInt16(kVK_ANSI_K), "l": UInt16(kVK_ANSI_L),
        "m": UInt16(kVK_ANSI_M), "n": UInt16(kVK_ANSI_N), "o": UInt16(kVK_ANSI_O),
        "p": UInt16(kVK_ANSI_P), "q": UInt16(kVK_ANSI_Q), "r": UInt16(kVK_ANSI_R),
        "s": UInt16(kVK_ANSI_S), "t": UInt16(kVK_ANSI_T), "u": UInt16(kVK_ANSI_U),
        "v": UInt16(kVK_ANSI_V), "w": UInt16(kVK_ANSI_W), "x": UInt16(kVK_ANSI_X),
        "y": UInt16(kVK_ANSI_Y), "z": UInt16(kVK_ANSI_Z),
    ]
}
