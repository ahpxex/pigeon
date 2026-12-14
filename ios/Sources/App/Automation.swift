import Foundation
import PigeonLink
import PigeonReplica
import UIKit

/// A command channel for driving the app on the simulator from a script
/// (scripts/ios-e2e.ts), without touching the screen:
///
///   1. the script writes a command as JSON into the app's data container,
///      `Documents/automation/inbox/<sortable name>.json`;
///   2. it posts the Darwin notification `dev.ahpx.pigeon.mobile.automation`
///      (`xcrun simctl spawn <device> notifyutil -p …`);
///   3. the app runs every inbox command in name order, deleting each, and
///      rewrites `Documents/automation/state.json` (also after each new
///      frame a terminal draws, and each change to what an input method
///      is composing).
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
///   compose {text, selected?}     an input method composing (setMarkedText;
///                                 selected: UTF-16 [location, length])
///   ime-insert {text}             an input method committing a candidate
///                                 (insertText over the composition)
///   commit                        an input method committing as shown
///                                 (unmarkText)
///   forget {mac}                  unpair a Mac on the phone's side
///   open-link {link}              a link from outside the app: asks first
///   confirm-pairing / cancel-pairing   answer that
///   tap                           tap the terminal (focus or unfocus)
///   bar    {button}               tap a keyboard bar button (esc, ctrl, …)
///   zoom   {level, x?, y?}        zoom as a pinch at (x, y), fractions of the
///                                 visible area (default 0, 1: bottom left)
///   pan    {x}                    scroll sideways to content x (points)
///   scroll {row?, by?}            put scrollback row `row` at the top, move by
///                                 `by` rows (negative: up), or
///                                 back to the live screen without one
///                                 (state: screen.scrollLanded, the fitted
///                                 rows shown right then)
///   view   {mode}                 a tab's view: "chat" or "terminal"
///   agent-send {text}             write a message in the chat and send it
///   agent-interrupt               the chat's stop button
///   agent-expand {id}             tap a timeline row (a tool) open or shut
///   agent-decide {request, decision, reason?, picks?}
///                                 a request card's buttons: decision is
///                                 allow, deny or answer (picks: one
///                                 {options, custom, useCustom} per question)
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
    private static weak var chat: AgentChatModel?
    private static var state: [String: Any] = [:]
    private static var commandsRun = 0
    private static var lastCols = 0
    /// Where the keyboard (with its bar) starts, in window points; nil while hidden.
    private static var keyboardTop: CGFloat?
    private static var scrollLanded: Any?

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
        NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: .main
        ) { note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated {
                let height = UIScreen.main.bounds.height
                keyboardTop = end.flatMap { $0.minY < height ? $0.minY : nil }
                writeState()
            }
        }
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
        case "open-link":
            model.offer(link: string("link"))
        case "confirm-pairing":
            Task { await model.confirmPairing(); writeState() }
        case "cancel-pairing":
            model.showPairing = false
            if case .confirm = model.pairing { model.pairing = .idle }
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
        case "compose":
            let text = string("text")
            let selected = (command["selected"] as? [NSNumber]).map { NSRange(location: $0[0].intValue, length: $0[1].intValue) }
            terminal?.setMarkedText(text, selectedRange: selected ?? NSRange(location: (text as NSString).length, length: 0))
        case "ime-insert":
            terminal?.insertText(string("text"))
        case "commit":
            terminal?.unmarkText()
        case "paste":
            if let terminal { terminal.session.send(.paste(tab: terminal.tabID, text: string("text"))) }
        case "tap":
            terminal?.tapped()
        case "bar":
            terminal?.pressBarButton(string("button"))
        case "scroll":
            if let row = command["row"] as? NSNumber {
                terminal?.scroll(toTopRow: row.intValue)
            } else if let rows = command["by"] as? NSNumber {
                terminal?.scroll(byRows: rows.intValue)
            } else {
                terminal?.scrollToLive()
            }
            // What the scroll landed on, before any frame re-places it: a
            // place in estimated scrollback is captured and re-anchored on
            // the next frames, and what is shown must not change then.
            scrollLanded = terminal.flatMap { fitReport($0)?["shown"] }
        case "zoom":
            // As a pinch would: the content under the point (fractions of
            // the visible area, default bottom left, where the prompt is)
            // stays under it.
            guard let terminal, let level = command["level"] as? NSNumber else { break }
            let visible = terminal.zoomState.visible
            let fx = (command["x"] as? NSNumber)?.doubleValue ?? 0
            let fy = (command["y"] as? NSNumber)?.doubleValue ?? 1
            let point = CGPoint(x: visible.width * fx, y: visible.height * fy)
            let size = terminal.contentSize
            let anchor = CGPoint(x: (visible.minX + point.x) / max(size.width, 1),
                                 y: (visible.minY + point.y) / max(size.height, 1))
            terminal.zoom(to: CGFloat(level.doubleValue), keeping: anchor, at: point)
        case "pan":
            // A horizontal drag to content x (points).
            guard let terminal, let x = command["x"] as? NSNumber else { break }
            let maxX = max(0, terminal.contentSize.width - terminal.bounds.width)
            terminal.setContentOffset(CGPoint(x: min(max(0, CGFloat(x.doubleValue)), maxX),
                                              y: terminal.contentOffset.y), animated: false)
        case "layout":
            // As the menu's Fit to Phone / Mac Layout would.
            guard let layout = TerminalLayout(rawValue: string("mode")) else { break }
            guard let terminal else { break }
            UserDefaults.standard.set(layout.rawValue, forKey: terminal.layoutDefaultsKey)
            terminal.preferredLayout = layout
        case "font":
            // As a pinch in the fit layout would.
            guard let size = command["size"] as? NSNumber else { break }
            terminal?.setFitFontSize(CGFloat(size.doubleValue))
        case "view":
            chat?.mode = AgentChatModel.Mode(rawValue: string("mode"))
        case "agent-send":
            guard let chat else { break }
            chat.draft = string("text")
            chat.send()
        case "agent-interrupt":
            chat?.interrupt()
        case "agent-expand":
            chat?.toggleExpanded(string("id"))
        case "agent-decide":
            guard let chat else { break }
            let decision: PigeonLink.Link.Agent.Decision
            switch string("decision") {
            case "allow": decision = .allow
            case "deny": decision = .deny(reason: command["reason"] as? String)
            default:
                let picks = (command["picks"] as? [[String: Any]] ?? []).map { pick in
                    PigeonLink.Link.Agent.Pick(
                        options: (pick["options"] as? [NSNumber] ?? []).map(\.intValue),
                        custom: pick["custom"] as? String ?? "",
                        useCustom: pick["useCustom"] as? Bool ?? false)
                }
                decision = .answer(picks)
            }
            let request = string("request")
            Task { await chat.decide(request, decision) }
        case "forget":
            if let session = model.session(string("mac")) { model.forget(session) }
        default:
            break
        }
    }

    /// A tab screen appeared: the chat commands drive its model.
    static func chatAppeared(_ model: AgentChatModel) {
        guard enabled else { return }
        chat = model
        writeState()
    }

    /// Called whenever a terminal view drew a new frame.
    /// The composition is drawn on the phone only (the Mac gets nothing
    /// until it commits), so no frame from the Mac rewrites the state.
    static func compositionChanged(_ view: TerminalView) {
        guard enabled else { return }
        terminal = view
        writeState()
    }

    static func terminalDrew(_ view: TerminalView, frame: ScreenFrame) {
        guard enabled else { return }
        terminal = view
        var screen: [String: Any] = [
            "mac": view.session.id, "tab": view.tabID, "text": frame.plainText,
            "cols": frame.cols, "rows": frame.rows.count - frame.rowsAbove,
            "scrollTotal": frame.scrollbar.total, "atBottom": frame.scrollbar.atBottom,
            "offset": frame.scrollbar.offset,
        ]
        if let cursor = frame.cursor { screen["cursor"] = [cursor.x, cursor.y - frame.rowsAbove] }
        state["screen"] = screen
        lastCols = frame.cols
        writeState()
    }

    /// The fit layout as drawn now (it changes with every scroll, not only
    /// with frames): the lines its rows hold (the source's lines,
    /// unchanged), the rows on screen, and the cursor among them.
    private static func fitReport(_ view: TerminalView) -> [String: Any]? {
        guard view.shownLayout == .fit, let layout = view.fit.layout else { return nil }
        let height = max(view.fit.metrics.height, 1)
        // Every row any part of which is readable (below the bars, above
        // the home indicator).
        let top = Int(floor(view.readableTop / height)) - view.fit.placement.rowsAbove
        let bottom = Int(ceil((view.readableTop + view.readableHeight) / height)) - view.fit.placement.rowsAbove
        let shown = layout.slice(from: top, to: bottom)
        var fit: [String: Any] = [
            "cols": view.fit.cols, "fontSize": Double(view.fit.metrics.size),
            "lines": layout.frame.logicalLines, "rows": layout.frame.rows.count,
            "shown": shown.rows.map(Self.rowText), "firstShown": max(0, top),
            "reachesEnd": layout.reachesEnd, "startsMidLine": layout.startsMidLine,
            "canvasRight": Double(view.canvas.frame.maxX), "width": Double(view.bounds.width),
            "contentWidth": Double(view.contentSize.width),
        ]
        if let screenTop = layout.screenTop { fit["screenTopShown"] = screenTop - max(0, top) }
        if let cursor = layout.frame.cursor {
            fit["cursor"] = [cursor.x, cursor.y - max(0, top)]
            fit["cursorLine"] = Self.rowText(layout.frame.rows[cursor.y])
        }
        return fit
    }

    private static func rowText(_ row: [ScreenFrame.Cell]) -> String {
        var line = ""
        for cell in row where cell.width != 0 { line += cell.text.isEmpty ? " " : cell.text }
        while line.last == " " { line.removeLast() }
        return line
    }

    static func writeState() {
        guard enabled, let model else { return }
        state["commandsRun"] = commandsRun
        switch model.pairing {
        case .confirm(let code): state["pairing"] = "confirm(\(code.name), \(code.fingerprint))"
        default: state["pairing"] = "\(model.pairing)"
        }
        if let terminal, terminal.window != nil {
            if var screen = state["screen"] as? [String: Any] {
                screen["layout"] = terminal.shownLayout.rawValue
                screen["fit"] = fitReport(terminal)
                screen["scrollLanded"] = scrollLanded
                state["screen"] = screen
            }
            let position = terminal.scrollPosition
            let frame = terminal.convert(terminal.bounds, to: nil)
            let shownFrame: [Double] = [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) }
            // The content's (top, bottom), then the view's safe area's.
            let insets: [Double] = [terminal.contentInset.top, terminal.contentInset.bottom,
                                    terminal.safeAreaInsets.top, terminal.safeAreaInsets.bottom].map { Double($0) }
            state["terminal"] = [
                "tab": terminal.tabID, "firstResponder": terminal.isFirstResponder,
                "latched": Int(terminal.latchedModifiers.rawValue),
                "topRow": position.topRow, "following": position.following,
                "zoom": Double(terminal.zoomState.level), "fontSize": Double(terminal.zoomState.fontSize),
                "contentWidth": Double(terminal.zoomState.contentWidth),
                "visibleX": Double(terminal.zoomState.visible.minX), "visibleWidth": Double(terminal.zoomState.visible.width),
                "cellWidth": Double(terminal.zoomState.contentWidth) / Double(max(1, lastCols)),
                "frame": shownFrame, "insets": insets,
                "bottom": Double(frame.maxY - terminal.contentInset.bottom), "keyboardTop": keyboardTop.map(Double.init) as Any,
                "keyboardBar": terminal.isFirstResponder ? terminal.keyboardBarFrames : [:],
                "readableTop": Double(frame.minY + terminal.contentInset.top),
                "composition": terminal.composition.text.isEmpty ? NSNull() : [
                    "text": terminal.composition.text,
                    "frame": terminal.canvas.compositionFrame.map { rect -> [Double] in
                        let shown = terminal.canvas.convert(rect, to: nil)
                        return [shown.minX, shown.minY, shown.width, shown.height].map(Double.init)
                    } ?? [],
                ] as Any,
            ]
        } else {
            state["terminal"] = nil
        }
        if let chat {
            let view = chat.view
            state["chat"] = [
                "tab": chat.tabID,
                "mode": chat.shownMode(agentTab: view.status.source != nil).rawValue,
                "source": view.status.source as Any,
                "state": view.status.state?.rawValue as Any,
                "attention": view.status.attention as Any,
                "workingFor": view.workingFor() as Any,
                "exchanges": view.exchanges.map { exchange -> [String: Any] in
                    ["id": exchange.id, "prompt": exchange.prompt as Any, "reply": exchange.reply as Any,
                     "finished": exchange.finished]
                },
                "requests": view.status.requests.map { request -> [String: Any] in
                    ["id": request.id, "kind": request.kind.rawValue, "tool": request.tool, "input": request.input]
                },
                "timeline": TimelineRow.rows(view.timeline).map { row -> [String: Any] in
                    switch row.kind {
                    case .thoughts(let count): return ["id": row.id, "kind": "thoughts", "count": count]
                    case .item(let item):
                        switch item.content {
                        case .prompt(let text): return ["id": row.id, "kind": "prompt", "text": text]
                        case .text(let text): return ["id": row.id, "kind": "text", "text": text]
                        case .notice(let text): return ["id": row.id, "kind": "notice", "text": text]
                        case .tool(let tool):
                            return ["id": row.id, "kind": "tool", "name": tool.name, "summary": tool.summary,
                                    "status": tool.status.rawValue, "expanded": chat.expanded.contains(row.id)]
                        case .thinking, .unknown: return ["id": row.id, "kind": "other"]
                        }
                    }
                },
                "timelineHasOlder": view.timelineHasOlder,
                "outbox": chat.outbox.map { ["text": $0.text, "delivered": $0.delivered] },
                "draft": chat.draft,
                "error": chat.error as Any,
                "composeProblem": chat.composeProblem as Any,
            ] as [String: Any]
        } else {
            state["chat"] = nil
        }
        state["path"] = model.path.map { "\($0)" }
        state["macs"] = model.sessions.map { session -> [String: Any] in
            ["id": session.id, "name": session.mac.name, "status": "\(session.status)",
             "route": session.route?.rawValue as Any, "relay": session.mac.relay?.absoluteString as Any,
             "tabs": session.tabs.map { ["id": $0.id, "title": $0.title] }]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
        else { return }
        try? data.write(to: directory.appendingPathComponent("state.json"), options: .atomic)
    }
}
