import AppKit
import Combine
import GhosttyKit

/// One terminal tab. Owns its surface view (and therefore the shell
/// process) for the tab's whole lifetime, whether or not it is visible.
final class TerminalTab: Identifiable, ObservableObject {
    let id = UUID()
    let surfaceView: Ghostty.SurfaceView

    /// Viewers mirroring this terminal (phones). Idle until one subscribes.
    lazy var broadcast = TerminalBroadcast(surfaceView: surfaceView)

    /// User-assigned name. When set it wins over the shell-reported title.
    @Published var customTitle: String?

    /// Model-generated summary of what's happening in this terminal
    /// (TabTitleSummarizer): refreshed automatically as the user submits
    /// prompts to a coding agent (if enabled), or on demand from the
    /// tab's context menu. A user rename still wins.
    @Published var aiTitle: String?

    /// OpenMoji code shown in the sidebar; random at birth, user-pickable.
    @Published var iconCode: String = TabIcon.random()

    /// Sidebar group membership; nil = top level.
    @Published var groupID: TabGroup.ID?

    /// Last directory folder auto-grouping acted on. A manual group
    /// assignment sticks until the shell actually changes directory
    /// again — only a real cwd change re-engages auto-grouping.
    var lastAutoGroupedPwd: String?
    /// Subscription to the surface's OSC 7 pwd reports (set up by the
    /// owning TabManager).
    var pwdObserver: AnyCancellable?

    /// A coding-agent hook reported that the agent is working. The
    /// sidebar swaps the icon for a spinner until an idle hook arrives.
    @Published var isBusy = false

    /// Work finished while the user was looking elsewhere — a dot at
    /// the end of the sidebar label until the tab is viewed again.
    /// Maintained by TabActivityMonitor.
    @Published var hasUnread = false

    /// Scrollback search state (cmd+F), one per tab.
    @MainActor let search = TerminalSearchModel()

    init?(app: ghostty_app_t, workingDirectory: String? = nil, initialInput: String? = nil) {
        let view = Ghostty.SurfaceView(
            app: app, workingDirectory: workingDirectory, initialInput: initialInput)
        guard view.surface != nil else { return nil }
        self.surfaceView = view
    }

    /// Sidebar label: custom name > AI summary > working directory >
    /// shell title.
    @MainActor
    var displayTitle: String {
        if let customTitle { return customTitle }
        if let aiTitle { return aiTitle }
        if let pwd = surfaceView.pwd {
            switch AppSettings.shared.labelStyle {
            case .folderName: return Self.folderLabel(pwd)
            case .fullPath: return (pwd as NSString).abbreviatingWithTildeInPath
            }
        }
        return surfaceView.title
    }

    /// "~/code/pigeon" -> "pigeon", home itself -> "~".
    static func folderLabel(_ pwd: String) -> String {
        let abbreviated = (pwd as NSString).abbreviatingWithTildeInPath
        if abbreviated == "~" { return "~" }
        return (abbreviated as NSString).lastPathComponent
    }
}

/// A collapsible section of tabs in the sidebar.
final class TabGroup: Identifiable, ObservableObject {
    let id = UUID()
    @Published var name: String
    @Published var isExpanded = true

    /// Directory this group was auto-created for (folder auto-grouping).
    /// nil = user-created; auto groups are pruned when they empty out,
    /// user groups stay until deleted.
    var autoPath: String?

    init(name: String) {
        self.name = name
    }
}

/// Ordered tab list plus selection for one terminal window. Every window
/// owns an instance; ghostty actions arrive via NotificationCenter and
/// each manager only handles the ones about surfaces it owns.
@MainActor
final class TabManager: ObservableObject {
    /// All live managers, in window-creation order. Weakly held — a
    /// manager dies with its window's scene state.
    private struct WeakBox { weak var value: TabManager? }
    private static var registry: [WeakBox] = []

    static var all: [TabManager] {
        registry.compactMap(\.value)
    }

    /// Fires when a window's manager joins or leaves `all`.
    static let registryChanged = PassthroughSubject<Void, Never>()

    /// The manager of the frontmost terminal window; app-scoped requests
    /// (menu items, the driver) act on it. keyWindow is nil while the app
    /// is inactive (e.g. driver requests from a background curl), so fall
    /// back to front-to-back window order, which survives deactivation.
    static var forKeyWindow: TabManager? {
        let managers = all
        if let key = NSApp.keyWindow ?? NSApp.mainWindow,
           let manager = managers.first(where: { $0.window === key }) {
            return manager
        }
        for window in NSApp.orderedWindows {
            if let manager = managers.first(where: { $0.window === window }) {
                return manager
            }
        }
        return managers.first
    }

    static func manager(owning view: Ghostty.SurfaceView) -> TabManager? {
        all.first { $0.tab(owning: view) != nil }
    }

    /// The tab whose surface carries this `PIGEON_SURFACE_ID` (what
    /// hooks and the agent client report), with its window's manager.
    static func owner(ofAgentSurface surfaceID: String) -> (TabManager, TerminalTab)? {
        for manager in all {
            if let tab = manager.tabs.first(where: { $0.surfaceView.agentSurfaceID == surfaceID }) {
                return (manager, tab)
            }
        }
        return nil
    }

    static func tab(agentSurfaceID surfaceID: String) -> TerminalTab? {
        owner(ofAgentSurface: surfaceID)?.1
    }

    /// The hosting window; wired up by WindowBridge once it exists.
    weak var window: NSWindow?

    /// Per-window sidebar state (width/collapse), persisted app-wide.
    let workspace = WorkspaceState()

    @Published private(set) var tabs: [TerminalTab] = []
    @Published private(set) var groups: [TabGroup] = []
    @Published var selectedTabID: TerminalTab.ID?

    var selectedTab: TerminalTab? {
        tabs.first { $0.id == selectedTabID }
    }

    var ungroupedTabs: [TerminalTab] {
        tabs.filter { $0.groupID == nil }
    }

    func tabs(in group: TabGroup) -> [TerminalTab] {
        tabs.filter { $0.groupID == group.id }
    }

    init() {
        Self.registry.removeAll { $0.value == nil }
        Self.registry.append(WeakBox(value: self))
        Self.registryChanged.send()

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(handleNewTab), name: .pigeonNewTab, object: nil)
        center.addObserver(
            self, selector: #selector(handleCloseTab), name: .pigeonCloseTab, object: nil)
        center.addObserver(
            self, selector: #selector(handleGotoTab), name: .pigeonGotoTab, object: nil)

        newTab()
    }

    /// Tabs in the order the sidebar displays them: top level first,
    /// then each group's members. cmd+1-9 and the held-cmd indicators
    /// follow this order so what you see is what you jump to.
    var visualOrderedTabs: [TerminalTab] {
        ungroupedTabs + groups.flatMap { group in tabs.filter { $0.groupID == group.id } }
    }

    /// Open a tab and select it. `workingDirectory` / `initialInput` are
    /// passed to the new surface (see Ghostty.SurfaceView.init).
    @discardableResult
    func newTab(workingDirectory: String? = nil, initialInput: String? = nil) -> TerminalTab? {
        guard let app = Ghostty.App.shared.app,
              let tab = TerminalTab(
                  app: app, workingDirectory: workingDirectory, initialInput: initialInput)
        else { return nil }
        // A tab opened while a grouped tab is selected joins that group.
        tab.groupID = selectedTab?.groupID
        // Keep icons distinct across open tabs.
        tab.iconCode = TabIcon.random(
            excluding: Set(tabs.map(\.iconCode)),
            category: AppSettings.shared.iconCategory)
        tabs.append(tab)
        selectedTabID = tab.id
        observePwd(tab)
        return tab
    }

    // MARK: Folder auto-grouping

    /// Follow the shell's OSC 7 pwd reports: a tab entering a directory
    /// joins (or creates) that directory's group, named after the
    /// folder. Home counts as "no project" and returns the tab to the
    /// top level. Only reacts to actual cwd *changes*, so a manual
    /// group assignment holds until the next cd.
    private func observePwd(_ tab: TerminalTab) {
        tab.pwdObserver = tab.surfaceView.$pwd
            .removeDuplicates()
            .sink { [weak self, weak tab] pwd in
                guard let self, let tab else { return }
                self.autoGroup(tab, pwd: pwd)
            }
    }

    private func autoGroup(_ tab: TerminalTab, pwd: String?) {
        guard AppSettings.shared.autoGroupByFolder,
              let pwd, !pwd.isEmpty,
              tab.lastAutoGroupedPwd != pwd
        else { return }
        let previous = tab.lastAutoGroupedPwd
        tab.lastAutoGroupedPwd = pwd

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if pwd == home {
            // Genuinely cd'ing back home leaves the group; the shell's
            // *initial* report (previous == nil) must not tear a fresh
            // tab out of the group it inherited from the selected tab.
            if previous != nil { assign(tab, to: nil) }
        } else {
            let label = TerminalTab.folderLabel(pwd)
            // This directory's own group first; then a group the user
            // made under the same name, which the tab joins as a guest —
            // it stays the user's (no autoPath, so it is never pruned).
            // Another directory's auto group of the same name ("src") is
            // not reused: retargeting it would pull its tabs along.
            let group = groups.first { $0.autoPath == pwd }
                ?? groups.first { $0.autoPath == nil && $0.name == label }
                ?? createAutoGroup(named: label, for: pwd)
            assign(tab, to: group)
        }
    }

    private func createAutoGroup(named name: String, for path: String) -> TabGroup {
        let group = TabGroup(name: name)
        group.autoPath = path
        groups.append(group)
        return group
    }

    /// Auto-created groups vanish once their last tab moves on; groups
    /// the user made keep the existing keep-until-deleted behavior.
    private func pruneEmptyAutoGroups() {
        let occupied = Set(tabs.compactMap(\.groupID))
        groups.removeAll { $0.autoPath != nil && !occupied.contains($0.id) }
    }

    /// Close a tab, asking first when its process is still running (the
    /// kernel decides via confirm-close-surface + process state). Pass
    /// `confirmIfNeeded: false` for closes that must not prompt: the
    /// process already exited, or driver-initiated test closes.
    func close(_ tab: TerminalTab, confirmIfNeeded: Bool = true) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        guard confirmIfNeeded, tab.surfaceView.needsConfirmQuit else {
            forceClose(tab)
            return
        }
        CloseConfirmation.present(
            on: tab.surfaceView.window,
            message: "Close \"\(tab.displayTitle)\"?",
            detail: "The terminal still has a running process. "
                + "Closing the tab will kill it.",
            confirmTitle: "Close Tab"
        ) { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.forceClose(tab)
        }
    }

    /// Close several tabs together (close_tab:other / :right), asking
    /// once when any of them still has a running process.
    func close(_ targets: [TerminalTab]) {
        guard !targets.isEmpty else { return }
        let running = targets.filter { $0.surfaceView.needsConfirmQuit }.count
        let closeAll = { [weak self] in
            guard let self else { return }
            for tab in targets { self.forceClose(tab) }
        }
        guard running > 0 else {
            closeAll()
            return
        }
        let count = targets.count
        CloseConfirmation.present(
            on: targets.first?.surfaceView.window,
            message: "Close \(count) \(count == 1 ? "Tab" : "Tabs")?",
            detail: running == 1
                ? "One of them still has a running process. Closing will kill it."
                : "\(running) of them still have running processes. Closing will kill them.",
            confirmTitle: count == 1 ? "Close Tab" : "Close Tabs",
            onConfirm: closeAll)
    }

    private func forceClose(_ tab: TerminalTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let window = tab.surfaceView.window
        let next = selectedTabID == tab.id ? successor(ofClosing: tab) : nil
        TabActivityMonitor.shared.remove(
            tabID: tab.id, surfaceID: tab.surfaceView.agentSurfaceID)
        tabs.remove(at: index)
        tab.pwdObserver = nil
        pruneEmptyAutoGroups()
        // Free the kernel surface now; the view itself lingers until
        // SwiftUI re-renders, and close-then-quit checks the kernel first.
        tab.surfaceView.shutdownSurface()

        if tabs.isEmpty {
            // close() skips windowShouldClose, where a closing window's
            // manager normally retires; do it here or this window-less
            // manager stays in TabManager.all. (windowWillClose is no
            // substitute: SwiftUI sends it for a new window while that
            // window is still being set up.)
            terminateAllTabs()
            window?.close()
            return
        }
        if let next {
            select(next)
        }
    }

    /// The tab to select when the selected `tab` closes: the next one
    /// the sidebar shows below it, else the one above — skipping tabs
    /// hidden in collapsed groups so the selection lands somewhere
    /// visible. Only when every other tab is hidden does it fall back to
    /// the nearest one (select() then expands its group).
    private func successor(ofClosing tab: TerminalTab) -> TerminalTab? {
        let ordered = visualOrderedTabs
        guard let position = ordered.firstIndex(where: { $0.id == tab.id }) else { return nil }
        let after = ordered[(position + 1)...]
        let before = ordered[..<position].reversed()
        let candidates = Array(after) + Array(before)
        let collapsed = Set(groups.filter { !$0.isExpanded }.map(\.id))
        return candidates.first { $0.groupID.map { !collapsed.contains($0) } ?? true }
            ?? candidates.first
    }

    /// Whether closing the whole window should ask the user first.
    var needsConfirmClose: Bool {
        tabs.contains { $0.surfaceView.needsConfirmQuit }
    }

    /// Drop every tab at once, releasing the surfaces (and shells) without
    /// the close-last-tab window dance. Called when the window goes away —
    /// SwiftUI may keep the scene state alive afterwards, so also retire
    /// this manager from the registry.
    func terminateAllTabs() {
        for tab in tabs {
            TabActivityMonitor.shared.remove(
                tabID: tab.id, surfaceID: tab.surfaceView.agentSurfaceID)
            tab.surfaceView.shutdownSurface()
        }
        tabs.removeAll()
        selectedTabID = nil
        Self.registry.removeAll { $0.value === self || $0.value == nil }
        Self.registryChanged.send()
    }

    // MARK: Groups
    //
    // Groups may be empty (created ahead of use); they only disappear via
    // deleteGroup or when a just-created group's name edit is cancelled.

    @discardableResult
    func createGroup(named name: String? = nil) -> TabGroup {
        let group = TabGroup(name: name ?? nextGroupName())
        groups.append(group)
        return group
    }

    /// "Group N" with the smallest N not already taken (counting groups
    /// misnumbers after a deletion and repeats names).
    private func nextGroupName() -> String {
        let taken = Set(groups.map(\.name))
        var n = 1
        while taken.contains("Group \(n)") { n += 1 }
        return "Group \(n)"
    }

    /// Every way a tab changes group (cd, drag, menu, driver) goes
    /// through here, so an auto group left empty is pruned whichever
    /// way its last tab left.
    func assign(_ tab: TerminalTab, to group: TabGroup?) {
        // groupID lives on the tab, but which sidebar section a tab renders
        // in is derived state of this manager — publish the change here so
        // the sidebar recomputes its sections.
        objectWillChange.send()
        tab.groupID = group?.id
        pruneEmptyAutoGroups()
    }

    /// Delete a group; members (if any) return to the top level.
    func deleteGroup(_ group: TabGroup) {
        for tab in tabs where tab.groupID == group.id {
            tab.groupID = nil
        }
        groups.removeAll { $0.id == group.id }
    }

    /// Collapse state is read by the sidebar's body (derived state of the
    /// manager), so the toggle must publish through the manager too.
    func toggleExpanded(_ group: TabGroup) {
        objectWillChange.send()
        group.isExpanded.toggle()
    }

    func setExpanded(_ group: TabGroup, expanded: Bool) {
        guard group.isExpanded != expanded else { return }
        toggleExpanded(group)
    }

    func select(_ tab: TerminalTab) {
        // Selecting a tab hidden in a collapsed group reveals it.
        if let groupID = tab.groupID,
           let group = groups.first(where: { $0.id == groupID }),
           !group.isExpanded {
            toggleExpanded(group)
        }
        selectedTabID = tab.id
        tab.hasUnread = false
    }

    func clearUnreadForSelectedTab() {
        selectedTab?.hasUnread = false
    }

    /// Move a tab so it takes the position currently held by `target`.
    /// Used by drag-reordering (live, as the drag hovers rows).
    func move(tabID: TerminalTab.ID, before target: TerminalTab.ID) {
        guard tabID != target,
              let from = tabs.firstIndex(where: { $0.id == tabID }),
              let to = tabs.firstIndex(where: { $0.id == target })
        else { return }
        tabs.move(
            fromOffsets: IndexSet(integer: from),
            toOffset: to > from ? to + 1 : to)
    }

    /// Move a tab within its own container (its group, or the top level).
    /// `index` addresses the container's member list, not the global array.
    func move(tabID: TerminalTab.ID, toContainerIndex index: Int) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        let members = tabs.filter { $0.groupID == tab.groupID }
        guard members.indices.contains(index),
              let globalTarget = tabs.firstIndex(where: { $0.id == members[index].id })
        else { return }
        move(tabID: tabID, toIndex: globalTarget)
    }

    /// Move a tab to an absolute index (driver/testing).
    func move(tabID: TerminalTab.ID, toIndex index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == tabID }),
              tabs.indices.contains(index)
        else { return }
        tabs.move(
            fromOffsets: IndexSet(integer: from),
            toOffset: index > from ? index + 1 : index)
    }

    private func tab(owning view: Ghostty.SurfaceView) -> TerminalTab? {
        tabs.first { $0.surfaceView === view }
    }

    @objc private func handleNewTab(_ notification: Notification) {
        // Surface-originated (cmd+T in a terminal): only its own window's
        // manager reacts. Menu fallback (nil object): the key window's.
        if let view = notification.object as? Ghostty.SurfaceView {
            guard tab(owning: view) != nil else { return }
        } else {
            guard Self.forKeyWindow === self else { return }
        }
        newTab()
    }

    @objc private func handleCloseTab(_ notification: Notification) {
        guard let view = notification.object as? Ghostty.SurfaceView,
              let tab = tab(owning: view)
        else { return }
        // Process-exit closes come flagged confirm=false; user closes
        // (cmd+W) come flagged true and prompt when a process is running.
        let confirm = notification.userInfo?["confirm"] as? Bool ?? true
        let scope = (notification.userInfo?["scope"] as? String)
            .flatMap(Ghostty.CloseTabScope.init(rawValue:)) ?? .this
        switch scope {
        case .this:
            close(tab, confirmIfNeeded: confirm)
        case .others:
            close(tabs.filter { $0.id != tab.id })
        case .right:
            // The sidebar is the tab bar: "right" is everything after this
            // tab in the order it shows them.
            let ordered = visualOrderedTabs
            guard let index = ordered.firstIndex(where: { $0.id == tab.id }) else { return }
            close(Array(ordered[(index + 1)...]))
        }
    }

    @objc private func handleGotoTab(_ notification: Notification) {
        guard let view = notification.object as? Ghostty.SurfaceView,
              tab(owning: view) != nil
        else { return }
        let ordered = visualOrderedTabs
        guard let raw = notification.userInfo?["goto"] as? Int32,
              !ordered.isEmpty,
              let current = selectedTab,
              let index = ordered.firstIndex(where: { $0.id == current.id })
        else { return }

        switch ghostty_action_goto_tab_e(raw) {
        case GHOSTTY_GOTO_TAB_PREVIOUS:
            select(ordered[(index + ordered.count - 1) % ordered.count])
        case GHOSTTY_GOTO_TAB_NEXT:
            select(ordered[(index + 1) % ordered.count])
        case GHOSTTY_GOTO_TAB_LAST:
            if let last = ordered.last { select(last) }
        default:
            // Positive values are 1-based tab indices (cmd+1 ... cmd+9),
            // counted in sidebar display order.
            let target = Int(raw) - 1
            guard ordered.indices.contains(target) else { return }
            select(ordered[target])
        }
    }
}
