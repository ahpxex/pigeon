import AppKit
import Foundation
import GhosttyKit
import Network
import SwiftUI

/// Debug automation server: lets an external agent drive Pigeon over
/// localhost HTTP, Chrome-DevTools style. Compiled into Debug builds
/// only (project.yml excludes Automation/DriverServer*.swift from
/// Release), starts only in the dev variant with PIGEON_DRIVER_PORT
/// set, and only binds to 127.0.0.1.
///
/// Protocol (all JSON unless noted):
///   GET  /state             -> {tabs: [{id, title, selected}], windowNumber, frame}
///   POST /tabs/new          -> {id}
///   POST /tabs/select       <- {"id": "..."}
///   POST /tabs/close        <- {"id": "..."}
///   POST /tabs/move         <- {"id": "...", "index": 0}
///   POST /tabs/rename       <- {"id": "...", "title": "..."} (empty resets)
///   POST /tabs/icon         <- {"id": "...", "icon": "1F54A"}
///   POST /groups/new        <- {"name": "..."} -> {id}
///   POST /groups/assign     <- {"tabId": "...", "groupId": "..."|null}
///   POST /input/text        <- raw body, pasted into the selected tab
///                              (goes through the paste path; use /input/key
///                              for enter/escape/ctrl-x)
///   POST /input/key         <- {"key": "enter"} — named key or "ctrl-x"
///   POST /input/shortcut    <- {"key": "f", "mods": ["cmd"]} — replays AppKit's key-equivalent
///                              order (window, then menu) (DriverServer+Keys)
///   POST /input/mouse, /input/type; GET /input/responder — click and type into Pigeon's own
///                              SwiftUI views, read who has the keyboard (DriverServer+Pointer)
///   GET  /text[?id=...][&viewport=1] -> raw text of the tab (default: selected):
///                              whole screen incl. scrollback, or just what's visible
///   GET  /sidebar           -> {collapsed, width}
///   POST /sidebar           <- {"collapsed": bool?, "width": number?}
///   GET  /settings          -> {labelStyle, iconCategory, appearance, accentHex}
///   POST /settings          <- partial update of the same keys
///                              (iconCategory/accentHex accept null)
///   GET  /agent/info        -> {port, token, defaultProvider, defaultModel}
///   POST /agent/provider    <- {name, baseURL, model, apiKey?} upsert + set default
///   POST /agent/default     <- {name, model?} switch default only, no mutation
///   POST /agent/provider/remove <- {name} (custom providers only)
///   GET  /titles/state      -> per-tab AI-title bookkeeping (DriverServer+Titles)
///   POST /titles/judge      <- {currentTitle, earlierRequests, newRequests}
///   GET/POST /agent/systemone, POST /agent/systemone/clear — decision-model
///                              override for evals (in-memory only)
///   POST /browser/open      <- {root, preview?} open browser, optionally preview a file
///   POST /browser/close     -> close every open file browser
///   POST /history/toggle    -> toggle selected tab's message history overlay
///   POST /links/resolve, /input/click, GET /links/menu — cmd+click links (DriverServer+Links)
///   POST /git/open, GET /git/state, POST /git/stage|unstage|… — Git sheet (DriverServer+Git)
final class DriverServer {
    static let shared = DriverServer()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "pigeon.driver")

    private init() {}

    private var port: UInt16 = 0

    func startIfConfigured() {
        // Second layer behind the Release exclusion: never in the
        // production variant, whatever its environment — the driver
        // types into terminals and hands out the agent token, and tests
        // only ever drive the dev build.
        guard AppVariant.isDev else { return }
        guard let portString = ProcessInfo.processInfo.environment["PIGEON_DRIVER_PORT"],
              let portNumber = UInt16(portString),
              let port = NWEndpoint.Port(rawValue: portNumber)
        else { return }

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        guard let listener = try? NWListener(using: params) else {
            Ghostty.logger.error("driver: failed to listen on port \(portNumber)")
            return
        }
        // Known before the first connection can arrive: the Host check
        // compares against it.
        self.port = portNumber
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            LocalHTTP.receiveRequest(
                on: connection, maxBodyBytes: 1024 * 1024, queue: self.queue
            ) { [weak self] request in
                guard let self else { return }
                guard self.isLocalClient(request) else {
                    LocalHTTP.send(LocalHTTP.Response(status: 403, error: "forbidden"), on: connection)
                    return
                }
                self.handle(request) { response in
                    LocalHTTP.send(response, on: connection)
                }
            }
        }
        // NWListener reports a bind conflict only through the state
        // callback after start(); a port held by another instance would
        // otherwise look like success while pigeonctl talks to the other
        // process. Wait for the outcome before logging it.
        let settled = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        _ = settled.wait(timeout: .now() + 5)
        listener.stateUpdateHandler = nil
        guard case .ready = listener.state else {
            Ghostty.logger.error("driver: could not bind 127.0.0.1:\(portNumber) state=\(String(describing: listener.state))")
            listener.cancel()
            return
        }
        self.listener = listener
        Ghostty.logger.info("driver: listening on 127.0.0.1:\(portNumber)")
    }

    /// The driver types into terminals and hands out the agent token, so
    /// it gets the same browser defenses as the agent server minus the
    /// token: a web page can POST text/plain to localhost (and DNS
    /// rebinding can make it same-origin), but it can't omit Origin on a
    /// cross-origin request or forge the Host header. curl and pigeonctl
    /// send neither problem.
    private func isLocalClient(_ request: LocalHTTP.Request) -> Bool {
        guard request.headers["origin"] == nil else { return false }
        let host = request.headers["host"] ?? ""
        return host == "127.0.0.1:\(port)" || host == "localhost:\(port)"
    }

    // MARK: Request handling

    private func handle(_ request: LocalHTTP.Request, completion: @escaping (LocalHTTP.Response) -> Void) {
        // All app/libghostty state must be touched on the main thread.
        Task { @MainActor in
            let response: LocalHTTP.Response
            if let asyncResponse = await self.handleAsyncOnMain(request) {
                response = asyncResponse
            } else {
                response = self.handleOnMain(request)
            }
            self.queue.async { completion(response) }
        }
    }

    @MainActor
    private func handleOnMain(_ request: LocalHTTP.Request) -> LocalHTTP.Response {
        // App-scoped requests act on the frontmost window's manager;
        // tab-id-addressed requests are resolved across all windows.
        guard let manager = TabManager.forKeyWindow else {
            return LocalHTTP.Response(status: 500, error: "no terminal window")
        }

        switch (request.method, request.path) {
        case ("GET", "/state"):
            let managers = TabManager.all
            let window = manager.window
                ?? manager.tabs.first?.surfaceView.window
                ?? NSApp.windows.first { $0.isVisible }
            var frame: [String: Double] = [:]
            if let f = window?.frame, let screen = window?.screen {
                // CG coordinates (top-left origin) so screencapture -R
                // could consume them directly if ever needed.
                frame = [
                    "x": f.origin.x,
                    "y": screen.frame.height - f.origin.y - f.height,
                    "w": f.width,
                    "h": f.height,
                ]
            }
            var tabsJSON: [[String: Any]] = []
            for m in managers {
                for tab in m.tabs {
                    tabsJSON.append([
                        "id": tab.id.uuidString,
                        "title": tab.displayTitle,
                        "busy": tab.isBusy,
                        "unread": tab.hasUnread,
                        "shellTitle": tab.surfaceView.title,
                        "pwd": tab.surfaceView.pwd as Any,
                        "selected": tab.id == m.selectedTabID,
                        "icon": tab.iconCode,
                        "groupId": tab.groupID?.uuidString as Any,
                        "windowNumber": m.window?.windowNumber ?? -1,
                        "surface": tab.surfaceView.agentSurfaceID,
                    ])
                }
            }
            let groupsJSON: [[String: Any]] = managers.flatMap(\.groups).map { group in
                [
                    "id": group.id.uuidString,
                    "name": group.name,
                    "expanded": group.isExpanded,
                    // Directory of a folder auto-group; null = user group.
                    "autoPath": group.autoPath ?? NSNull(),
                ]
            }
            let windowsJSON: [[String: Any]] = managers.map { m in
                [
                    "windowNumber": m.window?.windowNumber ?? -1,
                    "title": m.window?.title ?? NSNull(),
                    "tabs": m.tabs.count,
                    "key": m === manager,
                ]
            }
            let increments = window?.contentResizeIncrements ?? NSSize(width: 0, height: 0)
            let incrementsJSON: [String: Double] = [
                "w": Double(increments.width),
                "h": Double(increments.height),
            ]
            return LocalHTTP.Response(json: [
                "tabs": tabsJSON,
                "groups": groupsJSON,
                "windows": windowsJSON,
                "windowNumber": window?.windowNumber ?? -1,
                "frame": frame,
                "resizeIncrements": incrementsJSON,
            ])

        case ("POST", "/windows/new"):
            NotificationCenter.default.post(
                name: .pigeonNewWindow, object: nil, userInfo: ["id": UUID()])
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/windows/select"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let number = json["windowNumber"] as? Int,
                  let target = TabManager.all.first(where: { $0.window?.windowNumber == number })
            else { return LocalHTTP.Response(status: 404, error: "window not found") }
            target.window?.makeKeyAndOrderFront(nil)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/browser/open"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let rootPath = json["root"] as? String
            else { return LocalHTTP.Response(status: 400, error: "need {root, preview?}") }
            let root = URL(fileURLWithPath: rootPath).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else { return LocalHTTP.Response(status: 400, error: "root is not a directory") }

            var userInfo: [String: URL] = ["url": root]
            if let previewPath = json["preview"] as? String {
                let preview = URL(fileURLWithPath: previewPath).standardizedFileURL
                guard FileManager.default.fileExists(atPath: preview.path) else {
                    return LocalHTTP.Response(status: 400, error: "preview file not found")
                }
                userInfo["previewURL"] = preview
            }
            NotificationCenter.default.post(
                name: .pigeonOpenFileBrowser, object: nil, userInfo: userInfo)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/browser/close"):
            NotificationCenter.default.post(name: .pigeonCloseFileBrowser, object: nil)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/history/toggle"):
            NotificationCenter.default.post(
                name: .pigeonOpenMessageHistory, object: nil)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/tabs/new"):
            guard let tab = manager.newTab() else {
                return LocalHTTP.Response(status: 500, error: "failed to create tab")
            }
            return LocalHTTP.Response(json: ["id": tab.id.uuidString])

        case ("POST", "/tabs/select"):
            guard let (owner, tab) = locateTab(from: request) else {
                return LocalHTTP.Response(status: 404, error: "tab not found")
            }
            owner.select(tab)
            owner.window?.makeKeyAndOrderFront(nil)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/tabs/close"):
            guard let (owner, tab) = locateTab(from: request) else {
                return LocalHTTP.Response(status: 404, error: "tab not found")
            }
            // Driver closes never prompt — tests need determinism.
            owner.close(tab, confirmIfNeeded: false)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/tabs/activity"):
            // Simulate a coding-agent activity hook (same code path the
            // agent server's /activity endpoint uses) without needing
            // the per-launch token.
            // Accepts the same payload fields as /activity (reply,
            // message, ended, ...) via HookReport.
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let surface = json["surface"] as? String,
                  let report = HookReport(json: json)
            else { return LocalHTTP.Response(status: 400, error: "need {surface, event}") }
            guard TabActivityMonitor.shared.handle(report, surfaceID: surface)
            else { return LocalHTTP.Response(status: 404, error: "surface not found") }
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/tabs/move"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let id = json["id"] as? String,
                  let index = json["index"] as? Int,
                  let (owner, tab) = locateTab(id: id)
            else { return LocalHTTP.Response(status: 400, error: "need {id, index}") }
            owner.move(tabID: tab.id, toIndex: index)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/tabs/rename"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let id = json["id"] as? String,
                  let title = json["title"] as? String,
                  let (_, tab) = locateTab(id: id)
            else { return LocalHTTP.Response(status: 400, error: "need {id, title}") }
            tab.customTitle = title.isEmpty ? nil : title
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/tabs/summarize"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let id = json["id"] as? String,
                  let (_, tab) = locateTab(id: id)
            else { return LocalHTTP.Response(status: 400, error: "need {id}") }
            tab.customTitle = nil
            TabTitleSummarizer.shared.summarize(tab)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/tabs/icon"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let id = json["id"] as? String,
                  let icon = json["icon"] as? String,
                  let (_, tab) = locateTab(id: id),
                  TabIcon.codes.contains(icon)
            else { return LocalHTTP.Response(status: 400, error: "need {id, icon} with a known icon code") }
            tab.iconCode = icon
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/groups/new"):
            let json = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
            let group = manager.createGroup(named: json["name"] as? String)
            return LocalHTTP.Response(json: ["id": group.id.uuidString])

        case ("POST", "/groups/expand"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let id = json["id"] as? String,
                  let expanded = json["expanded"] as? Bool,
                  let group = manager.groups.first(where: { $0.id.uuidString == id })
            else { return LocalHTTP.Response(status: 400, error: "need {id, expanded}") }
            manager.setExpanded(group, expanded: expanded)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/groups/assign"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let tabID = json["tabId"] as? String,
                  let tab = manager.tabs.first(where: { $0.id.uuidString == tabID })
            else { return LocalHTTP.Response(status: 400, error: "need {tabId, groupId|null}") }
            if let groupID = json["groupId"] as? String {
                guard let group = manager.groups.first(where: { $0.id.uuidString == groupID })
                else { return LocalHTTP.Response(status: 404, error: "group not found") }
                manager.assign(tab, to: group)
            } else {
                manager.assign(tab, to: nil)
            }
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/input/text"):
            guard let tab = manager.selectedTab else {
                return LocalHTTP.Response(status: 404, error: "no selected tab")
            }
            guard let text = String(data: request.body, encoding: .utf8) else {
                return LocalHTTP.Response(status: 400, error: "body must be utf8 text")
            }
            tab.surfaceView.sendText(text)
            return LocalHTTP.Response(json: ["ok": true])

        case ("GET", "/scroll/atbottom"):
            guard let tab = manager.selectedTab else {
                return LocalHTTP.Response(status: 404, error: "no selected tab")
            }
            return LocalHTTP.Response(json: ["atBottom": tab.surfaceView.isScrolledToBottom()])

        case ("POST", "/input/scroll"):
            // Scroll the viewport by rows (negative = up), through the
            // ghostty binding path — same as a real scroll gesture.
            guard let tab = manager.selectedTab else {
                return LocalHTTP.Response(status: 404, error: "no selected tab")
            }
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let rows = json["rows"] as? Int
            else { return LocalHTTP.Response(status: 400, error: "need {rows}") }
            // scrollLines: negative scrolls up (into scrollback),
            // positive down — same sign convention as rows.
            tab.surfaceView.scrollLines(rows)
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/input/key"):
            guard let tab = manager.selectedTab else {
                return LocalHTTP.Response(status: 404, error: "no selected tab")
            }
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let name = json["key"] as? String
            else { return LocalHTTP.Response(status: 400, error: "body must be {\"key\": ...}") }
            guard sendNamedKey(name, to: tab.surfaceView) else {
                return LocalHTTP.Response(status: 400, error: "unknown key: \(name)")
            }
            return LocalHTTP.Response(json: ["ok": true])

        case ("GET", "/activity-hooks/state"):
            var status: [String: Bool] = ["reporter": ActivityHooks.isReporterInstalled()]
            for source in ActivityHooks.Source.allCases {
                status[source.rawValue] = ActivityHooks.isInstalled(source)
            }
            return LocalHTTP.Response(json: status)

        case ("GET", "/outline/state"):
            // Debug: outlines per surface (entry count / active).
            var result: [String: [String: Any]] = [:]
            let allTabs = TabManager.all.flatMap(\.tabs)
            for tab in allTabs {
                if let outline = AgentOutlineStore.outlineIfAny(for: tab.surfaceView.agentSurfaceID) {
                    result[tab.surfaceView.agentSurfaceID] = [
                        "active": outline.isActive,
                        "entries": outline.entries.count,
                        "last": outline.entries.last?.prompt ?? "",
                    ]
                }
            }
            return LocalHTTP.Response(json: result)

        case ("POST", "/activity-hooks/install"), ("POST", "/activity-hooks/remove"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let raw = json["source"] as? String,
                  let source = ActivityHooks.Source(rawValue: raw)
            else { return LocalHTTP.Response(status: 400, error: "need {source}") }
            do {
                if request.path.hasSuffix("/install") {
                    try ActivityHooks.install(source)
                } else {
                    try ActivityHooks.remove(source)
                }
                return LocalHTTP.Response(json: ["ok": true])
            } catch {
                return LocalHTTP.Response(status: 500, error: error.localizedDescription)
            }

        case ("GET", "/text"):
            let target: TerminalTab?
            if let id = request.query["id"] {
                target = locateTab(id: id)?.tab
            } else {
                target = manager.selectedTab
            }
            guard let tab = target else {
                return LocalHTTP.Response(status: 404, error: "tab not found")
            }
            let viewportOnly = request.query["viewport"] == "1"
            return LocalHTTP.Response(
                text: viewportOnly ? tab.surfaceView.viewportText() : tab.surfaceView.screenText())

        case ("POST", "/search"):
            guard let tab = manager.selectedTab else {
                return LocalHTTP.Response(status: 404, error: "no selected tab")
            }
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let query = json["query"] as? String
            else { return LocalHTTP.Response(status: 400, error: "body must be {\"query\": ...}") }
            if !tab.search.isOpen {
                tab.search.open(surfaceView: tab.surfaceView)
            }
            tab.search.query = query
            tab.search.rescan()
            return LocalHTTP.Response(json: searchJSON(tab.search))

        case ("POST", "/search/next"), ("POST", "/search/prev"):
            guard let tab = manager.selectedTab, tab.search.isOpen else {
                return LocalHTTP.Response(status: 404, error: "search not open")
            }
            if request.path == "/search/next" { tab.search.next() }
            else { tab.search.previous() }
            return LocalHTTP.Response(json: searchJSON(tab.search))

        case ("GET", "/search"):
            guard let tab = manager.selectedTab else {
                return LocalHTTP.Response(status: 404, error: "no selected tab")
            }
            tab.search.refreshOverlay()
            return LocalHTTP.Response(json: searchJSON(tab.search))

        case ("POST", "/search/close"):
            guard let tab = manager.selectedTab else {
                return LocalHTTP.Response(status: 404, error: "no selected tab")
            }
            tab.search.close()
            return LocalHTTP.Response(json: ["ok": true])

        case ("GET", "/sidebar"):
            let workspace = manager.workspace
            return LocalHTTP.Response(json: [
                "collapsed": workspace.sidebarCollapsed,
                "width": workspace.sidebarWidth,
            ])

        case ("POST", "/sidebar"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
            else { return LocalHTTP.Response(status: 400, error: "body must be JSON") }
            let workspace = manager.workspace
            if let collapsed = json["collapsed"] as? Bool {
                workspace.sidebarCollapsed = collapsed
            }
            if let width = json["width"] as? Double {
                workspace.sidebarWidth = WorkspaceState.clampWidth(width)
            }
            return LocalHTTP.Response(json: [
                "collapsed": workspace.sidebarCollapsed,
                "width": workspace.sidebarWidth,
            ])

        case ("GET", "/kernel"):
            return LocalHTTP.Response(json: kernelJSON())

        case ("POST", "/kernel/load"):
            // What the Terminal settings tab does when it appears: read
            // the values back from the loaded config (must never write).
            KernelSettings.shared.loadFromConfig()
            return LocalHTTP.Response(json: kernelJSON())

        case ("POST", "/kernel"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
            else { return LocalHTTP.Response(status: 400, error: "body must be JSON") }
            let kernel = KernelSettings.shared
            if let v = json["fontFamily"] as? String { kernel.fontFamily = v }
            if let v = json["fontSize"] as? Double { kernel.fontSize = v }
            if json.keys.contains("theme") {
                let id = json["theme"] as? String
                guard id == nil || TerminalTheme.theme(id: id) != nil else {
                    return LocalHTTP.Response(status: 400, error: "unknown theme")
                }
                kernel.themeID = id
            }
            if let v = json["cursorStyle"] as? String,
               let style = KernelSettings.CursorStyle(rawValue: v) {
                kernel.cursorStyle = style
            }
            if let v = json["backgroundOpacity"] as? Double { kernel.backgroundOpacity = v }
            kernel.apply()
            return LocalHTTP.Response(json: kernelJSON())

        case ("POST", "/ui/open-settings"):
            Ghostty.App.openSettingsWindow()
            return LocalHTTP.Response(json: [
                "windows": NSApp.windows.filter(\.isVisible).map(\.windowNumber),
            ])

        case ("POST", "/config/reload"):
            Ghostty.App.shared.reloadConfig()
            var fontSize: Float = -1
            var family: UnsafePointer<CChar>? = nil
            if let config = Ghostty.App.shared.config {
                let sizeKey = "font-size"
                _ = withUnsafeMutablePointer(to: &fontSize) {
                    ghostty_config_get(config, $0, sizeKey, UInt(sizeKey.count))
                }
                let familyKey = "font-family"
                _ = withUnsafeMutablePointer(to: &family) {
                    ghostty_config_get(config, $0, familyKey, UInt(familyKey.count))
                }
            }
            return LocalHTTP.Response(json: [
                "ok": true,
                "path": Ghostty.ConfigStore.configFileURL.path,
                "configFontSize": Double(fontSize),
                "configFontFamily": family.map { String(cString: $0) } as Any,
            ])

        case ("POST", "/agent/provider"):
            // Test/automation hook: upsert a custom provider and make it
            // the default. {name, baseURL, model, apiKey}
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let name = json["name"] as? String,
                  let baseURL = json["baseURL"] as? String,
                  let model = json["model"] as? String
            else { return LocalHTTP.Response(status: 400, error: "need {name, baseURL, model, apiKey?}") }
            let agent = AgentSettings.shared
            var provider: AgentProvider
            if let existing = agent.providers.first(where: { $0.name == name }) {
                provider = existing
            } else {
                provider = agent.addCustomProvider()
                provider.name = name
            }
            if !provider.isBuiltin {
                provider.baseURL = baseURL
                provider.models = [model]
            }
            if !provider.models.contains(model) { provider.models.append(model) }
            provider.selectedModel = model
            agent.update(provider)
            if let key = json["apiKey"] as? String {
                agent.setAPIKey(key, for: provider)
            }
            agent.defaultProviderID = provider.id
            return LocalHTTP.Response(json: [
                "id": provider.id.uuidString,
                "agentPort": Int(AgentServer.shared.port),
                "credentialsError": agent.credentialsError ?? NSNull(),
            ])

        case ("GET", "/agent/info"):
            // Eval/automation hook: where the agent endpoint lives, the
            // per-launch bearer token, and the active provider (so a test
            // run can restore it afterwards). Driver-only, dev-only.
            let agent = AgentSettings.shared
            let provider = agent.providers.first { $0.id == agent.defaultProviderID }
            return LocalHTTP.Response(json: [
                "port": Int(AgentServer.shared.port),
                "token": AgentServer.shared.token,
                "defaultProvider": provider?.name as Any,
                "defaultModel": provider?.selectedModel as Any,
            ])

        case ("POST", "/agent/default"):
            // Switch the default provider (and optionally its model)
            // without touching URL or API key — safe to use for restore.
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let name = json["name"] as? String
            else { return LocalHTTP.Response(status: 400, error: "need {name, model?}") }
            let agent = AgentSettings.shared
            guard var provider = agent.providers.first(where: { $0.name == name }) else {
                return LocalHTTP.Response(status: 404, error: "provider not found")
            }
            if let model = json["model"] as? String, !model.isEmpty {
                if !provider.models.contains(model) { provider.models.append(model) }
                provider.selectedModel = model
                agent.update(provider)
            }
            agent.defaultProviderID = provider.id
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/agent/provider/remove"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let name = json["name"] as? String
            else { return LocalHTTP.Response(status: 400, error: "need {name}") }
            let agent = AgentSettings.shared
            guard let provider = agent.providers.first(where: { $0.name == name }) else {
                return LocalHTTP.Response(status: 404, error: "provider not found")
            }
            guard !provider.isBuiltin else {
                return LocalHTTP.Response(status: 400, error: "cannot remove builtin provider")
            }
            agent.remove(provider)
            return LocalHTTP.Response(json: ["ok": true])

        case ("GET", "/settings"):
            return LocalHTTP.Response(json: settingsJSON())

        case ("POST", "/settings"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
            else { return LocalHTTP.Response(status: 400, error: "body must be JSON") }
            let settings = AppSettings.shared
            if let raw = json["labelStyle"] as? String {
                guard let style = AppSettings.LabelStyle(rawValue: raw)
                else { return LocalHTTP.Response(status: 400, error: "bad labelStyle") }
                settings.labelStyle = style
            }
            if json.keys.contains("iconCategory") {
                settings.iconCategory = json["iconCategory"] as? String
            }
            if let raw = json["appearance"] as? String {
                guard let appearance = AppSettings.Appearance(rawValue: raw)
                else { return LocalHTTP.Response(status: 400, error: "bad appearance") }
                settings.appearance = appearance
            }
            if json.keys.contains("accentHex") {
                settings.accentHex = json["accentHex"] as? String
            }
            if let enabled = json["aiTabTitles"] as? Bool {
                settings.aiTabTitles = enabled
            }
            if let enabled = json["autoGroupByFolder"] as? Bool {
                settings.autoGroupByFolder = enabled
            }
            if let enabled = json["codexWithoutDaemon"] as? Bool {
                settings.codexWithoutDaemon = enabled
            }
            return LocalHTTP.Response(json: settingsJSON())

        default:
            if let response = handleTitlesRoute(request) { return response }
            if let response = handleRemoteRoute(request) { return response }
            if let response = handleLinksRoute(request, manager: manager) { return response }
            if let response = handleGitRoute(request, manager: manager) { return response }
            if let response = handleKeysRoute(request, manager: manager) { return response }
            if let response = handlePointerRoute(request, manager: manager) { return response }
            if let response = handleMirrorRoute(request, manager: manager) { return response }
            if let response = handleMobileRoute(request) { return response }
            return LocalHTTP.Response(status: 404, error: "unknown endpoint \(request.method) \(request.path)")
        }
    }

    @MainActor
    private func searchJSON(_ search: TerminalSearchModel) -> [String: Any] {
        var json: [String: Any] = [
            "open": search.isOpen,
            "query": search.query,
            "count": search.matches.count,
            "visible": search.visibleRects.map(rectJSON),
        ]
        if let index = search.currentIndex { json["index"] = index }
        if let rect = search.currentRect { json["current"] = rectJSON(rect) }
        return json
    }

    private func rectJSON(_ rect: CGRect) -> [String: Double] {
        ["x": rect.minX, "y": rect.minY, "w": rect.width, "h": rect.height]
    }

    @MainActor
    private func kernelJSON() -> [String: Any] {
        let kernel = KernelSettings.shared
        return [
            "fontFamily": kernel.fontFamily,
            "fontSize": kernel.fontSize,
            "theme": kernel.themeID as Any,
            "cursorStyle": kernel.cursorStyle.rawValue,
            "backgroundOpacity": kernel.backgroundOpacity,
            "writeError": kernel.writeError as Any,
            "copyOnSelect": configEnum("copy-on-select") as Any,
            "clipboardWrite": configEnum("clipboard-write") as Any,
        ]
    }

    private func configEnum(_ name: String) -> String? {
        guard let config = Ghostty.App.shared.config else { return nil }
        var value: UnsafePointer<CChar>? = nil
        guard ghostty_config_get(config, &value, name, UInt(name.count)),
              let value
        else { return nil }
        return String(cString: value)
    }

    @MainActor
    private func settingsJSON() -> [String: Any] {
        let settings = AppSettings.shared
        return [
            "labelStyle": settings.labelStyle.rawValue,
            "iconCategory": settings.iconCategory as Any,
            "appearance": settings.appearance.rawValue,
            "accentHex": settings.accentHex as Any,
            "aiTabTitles": settings.aiTabTitles,
            "autoGroupByFolder": settings.autoGroupByFolder,
            "codexWithoutDaemon": settings.codexWithoutDaemon,
        ]
    }

    /// Named keys for /input/key. Keycodes are macOS virtual keycodes.
    @MainActor
    private func sendNamedKey(_ name: String, to view: Ghostty.SurfaceView) -> Bool {
        switch name {
        case "enter": view.sendKey(keyCode: 36, text: "\r", unshiftedCodepoint: 0x0D)
        case "tab": view.sendKey(keyCode: 48, text: "\t", unshiftedCodepoint: 0x09)
        case "escape": view.sendKey(keyCode: 53, text: "\u{1B}", unshiftedCodepoint: 0x1B)
        case "backspace": view.sendKey(keyCode: 51, text: "\u{7F}", unshiftedCodepoint: 0x7F)
        case "up": view.sendKey(keyCode: 126, text: nil)
        case "down": view.sendKey(keyCode: 125, text: nil)
        case "left": view.sendKey(keyCode: 123, text: nil)
        case "right": view.sendKey(keyCode: 124, text: nil)
        default:
            if name.hasPrefix("ctrl-"), name.count == 6,
               let letter = name.last?.asciiValue,
               letter >= UInt8(ascii: "a"), letter <= UInt8(ascii: "z") {
                // Encode as the corresponding C0 byte.
                let c0 = String(UnicodeScalar(letter - UInt8(ascii: "a") + 1))
                view.sendKey(
                    keyCode: 0,
                    text: c0,
                    unshiftedCodepoint: UInt32(letter),
                    mods: GHOSTTY_MODS_CTRL)
                return true
            }
            if name.hasPrefix("cmd-"), name.count == 5,
               let letter = name.last?.asciiValue,
               letter >= UInt8(ascii: "a"), letter <= UInt8(ascii: "z") {
                // Runs the ghostty keybinding path (cmd+w close tab, ...),
                // same as performKeyEquivalent would for real input.
                view.sendKey(
                    keyCode: 0,
                    text: nil,
                    unshiftedCodepoint: UInt32(letter),
                    mods: GHOSTTY_MODS_SUPER)
                return true
            }
            return false
        }
        return true
    }

    /// Resolve a tab id to its owning manager and tab, across all windows.
    @MainActor
    private func locateTab(id: String) -> (owner: TabManager, tab: TerminalTab)? {
        for manager in TabManager.all {
            if let tab = manager.tabs.first(where: { $0.id.uuidString == id }) {
                return (manager, tab)
            }
        }
        return nil
    }

    @MainActor
    private func locateTab(from request: LocalHTTP.Request) -> (owner: TabManager, tab: TerminalTab)? {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let id = json["id"] as? String
        else { return nil }
        return locateTab(id: id)
    }
}
