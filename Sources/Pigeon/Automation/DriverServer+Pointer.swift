import AppKit
import Carbon.HIToolbox

/// Driver routes for clicking and typing into Pigeon's own SwiftUI views
/// (the approval cards, …), which the other input routes don't reach:
/// /input/click goes to the terminal surface, /input/text and /input/key
/// to the kernel. These deliver synthesized events through the selected
/// tab's window (NSWindow.sendEvent), the way AppKit dispatches real ones —
/// hit-testing for the mouse, the first responder for keys — so focus
/// bugs (a text field losing the keyboard to the terminal) show up without
/// a real mouse or the app being frontmost.
///
///   POST /input/mouse      <- {"x": 640, "y": 140}
///                            a left click at a window point, measured in
///                            points from the window's top-left corner
///                            (screenshot pixels / backing scale)
///   POST /input/type       <- {"text": "Kiwi\n"}
///                            key presses to the window's first responder;
///                            "\n" presses Return. Printable ASCII only.
///   GET  /input/responder  -> {"responder": "<class>", "isSurface": bool,
///                             "isText": bool}
///                            who has the keyboard; isSurface = the selected
///                            tab's terminal, isText = a text field's editor
///   GET  /ui/frames        -> {"<id>": {"x","y","w","h"}, …}
///                            frames of views named with .driverFrame(id), in
///                            the same coordinates as /input/mouse
extension DriverServer {
    @MainActor
    func handlePointerRoute(_ request: LocalHTTP.Request, manager: TabManager) -> LocalHTTP.Response? {
        switch (request.method, request.path) {
        case ("GET", "/ui/frames"):
            var frames: [String: Any] = [:]
            for (id, frame) in DriverFrames.frames {
                frames[id] = ["x": frame.minX, "y": frame.minY, "w": frame.width, "h": frame.height]
            }
            return LocalHTTP.Response(json: frames)
        case ("POST", "/input/mouse"), ("POST", "/input/type"), ("GET", "/input/responder"):
            break
        default:
            return nil
        }
        guard let tab = manager.selectedTab, let window = tab.surfaceView.window else {
            return LocalHTTP.Response(status: 404, error: "no selected tab in a window")
        }
        let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]

        switch request.path {
        case "/input/mouse":
            guard let x = (json["x"] as? NSNumber)?.doubleValue,
                  let y = (json["y"] as? NSNumber)?.doubleValue
            else { return LocalHTTP.Response(status: 400, error: "body must be {\"x\": n, \"y\": n}") }
            // Window base coordinates have their origin at the bottom left.
            let point = NSPoint(x: x, y: window.frame.height - y)
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else {
                return LocalHTTP.Response(status: 500, error: "could not build the mouse events")
            }
            // A control that tracks the mouse runs a nested loop on
            // mouseDown that waits for the mouseUp in the event queue:
            // queue it first, then deliver the mouseDown.
            NSApp.postEvent(up, atStart: false)
            window.sendEvent(down)
            return LocalHTTP.Response(json: ["ok": true])

        case "/input/type":
            guard let text = json["text"] as? String,
                  text.unicodeScalars.allSatisfy({ $0 == "\n" || (0x20...0x7E).contains($0.value) })
            else { return LocalHTTP.Response(status: 400, error: "body must be {\"text\": printable ASCII and \\n}") }
            for character in text {
                let isReturn = character == "\n"
                let characters = isReturn ? "\r" : String(character)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        characters: characters, charactersIgnoringModifiers: characters,
                        isARepeat: false,
                        keyCode: isReturn ? UInt16(kVK_Return) : 0)
                    else { return LocalHTTP.Response(status: 500, error: "could not build a key event") }
                    window.sendEvent(event)
                }
            }
            return LocalHTTP.Response(json: ["ok": true])

        default: // /input/responder
            let responder = window.firstResponder
            return LocalHTTP.Response(json: [
                "responder": responder.map { String(describing: type(of: $0)) } ?? "none",
                "isSurface": responder === tab.surfaceView,
                "isText": (responder as? NSTextView)?.isFieldEditor == true,
            ])
        }
    }
}
