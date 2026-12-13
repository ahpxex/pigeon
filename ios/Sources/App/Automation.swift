import Foundation
import PigeonLink
import PigeonReplica

/// A command channel for driving the app on the simulator from a script
/// (scripts/ios-e2e.ts), without touching the screen:
///
///   1. the script writes a command as JSON into the app's data container,
///      `Documents/automation/inbox/<sortable name>.json`;
///   2. it posts the Darwin notification `dev.ahpx.pigeon.mobile.automation`
///      (`xcrun simctl spawn <device> notifyutil -p …`);
///   3. the app runs every inbox command in name order, deleting each, and
///      rewrites `Documents/automation/state.json` (also after each new
///      frame a terminal draws).
///
/// Not a URL scheme: iOS asks "Open in Pigeon?" for every `simctl openurl`,
/// and nothing can answer that from the command line.
///
/// Debug builds only, and only when launched with `-PigeonAutomation YES`
/// (`simctl launch` can pass it; nothing on a phone can). Otherwise nothing
/// is observed and nothing is written.
///
/// Commands (`{"command": …}` plus fields):
///   pair   {link}                 the pairing flow a scanned code starts
///   open   {mac?, tab}            show a tab (mac defaults to the first)
///   home                          back to the Mac list
///   type   {text}                 type, as the on-screen keyboard would
///   key    {name, mods?}          press a key (Link.Key names; mods bits
///                                 1 shift, 2 ctrl, 4 alt)
///   paste  {text}                 paste
///   forget {mac}                  unpair a Mac on the phone's side
///   state                         just rewrite the state file
@MainActor
enum Automation {
    #if DEBUG
    static let enabled = UserDefaults.standard.bool(forKey: "PigeonAutomation")
    #else
    static let enabled = false
    #endif

    static let notification = "dev.ahpx.pigeon.mobile.automation"

    private static weak var model: AppModel?
    private static weak var terminal: TerminalView?
    private static var state: [String: Any] = [:]
    private static var commandsRun = 0

    private static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("automation", isDirectory: true)
    }

    /// Starts listening, once, when the app launches.
    static func start(model: AppModel) {
        guard enabled, self.model == nil else { return }
        self.model = model
        try? FileManager.default.createDirectory(
            at: directory.appendingPathComponent("inbox"), withIntermediateDirectories: true)
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in Task { @MainActor in Automation.drainInbox() } },
            notification as CFString, nil, .deliverImmediately)
        drainInbox()
    }

    private static func drainInbox() {
        guard let model else { return }
        let inbox = directory.appendingPathComponent("inbox")
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in files {
            let data = try? Data(contentsOf: file)
            try? FileManager.default.removeItem(at: file)
            guard let data,
                  let command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            run(command, model: model)
            commandsRun += 1
        }
        writeState()
    }

    private static func run(_ command: [String: Any], model: AppModel) {
        let string = { (key: String) in command[key] as? String ?? "" }
        switch string("command") {
        case "pair":
            Task { await model.pair(link: string("link")); writeState() }
        case "open":
            guard let session = (command["mac"] as? String).flatMap(model.session) ?? model.sessions.first
            else { break }
            model.showPairing = false
            model.path = [.mac(session.id), .tab(mac: session.id, tab: string("tab"))]
        case "home":
            model.showPairing = false
            model.path = []
        case "type":
            terminal?.insertText(string("text"))
        case "key":
            let mods = PigeonLink.Link.Key.Mods(rawValue: (command["mods"] as? NSNumber)?.uint8Value ?? 0)
            terminal?.sendKey(string("name"), mods: mods)
        case "paste":
            if let terminal { terminal.session.send(.paste(tab: terminal.tabID, text: string("text"))) }
        case "forget":
            if let session = model.session(string("mac")) { model.forget(session) }
        default:
            break
        }
    }

    /// Called whenever a terminal view drew a new frame.
    static func terminalDrew(_ view: TerminalView, frame: ScreenFrame) {
        guard enabled else { return }
        terminal = view
        var screen: [String: Any] = [
            "mac": view.session.id, "tab": view.tabID, "text": frame.plainText,
            "cols": frame.cols, "rows": frame.rows.count - frame.rowsAbove,
            "scrollTotal": frame.scrollbar.total, "atBottom": frame.scrollbar.atBottom,
            "firstResponder": view.isFirstResponder,
        ]
        if let cursor = frame.cursor { screen["cursor"] = [cursor.x, cursor.y - frame.rowsAbove] }
        state["screen"] = screen
        writeState()
    }

    static func writeState() {
        guard enabled, let model else { return }
        state["commandsRun"] = commandsRun
        state["pairing"] = "\(model.pairing)"
        state["path"] = model.path.map { "\($0)" }
        state["macs"] = model.sessions.map { session -> [String: Any] in
            ["id": session.id, "name": session.mac.name, "status": "\(session.status)",
             "tabs": session.tabs.map { ["id": $0.id, "title": $0.title] }]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
        else { return }
        try? data.write(to: directory.appendingPathComponent("state.json"), options: .atomic)
    }
}
