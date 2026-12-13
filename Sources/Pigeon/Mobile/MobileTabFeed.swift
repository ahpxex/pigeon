import AppKit
import Combine
import PigeonLink

/// The tab list as the phone sees it, kept current from change signals
/// (no polling): windows coming and going, each window's tabs, groups and
/// selection, each tab's titles and busy/unread marks, each surface's
/// title and directory, agent sessions and approvals, and the label
/// style setting. Changes settle for a moment before the list is rebuilt,
/// and listeners hear only about lists that actually differ.
@MainActor
final class MobileTabFeed {
    static let shared = MobileTabFeed()

    private(set) var tabs: [Link.TabInfo] = []

    private var listeners: [UUID: ([Link.TabInfo]) -> Void] = [:]
    private var fixed: Set<AnyCancellable> = []
    private var perObject: Set<AnyCancellable> = []
    private var pending: DispatchWorkItem?
    private static let settle: TimeInterval = 0.15

    private init() {}

    /// Listen for changes while anything is listening.
    func listen(_ listener: @escaping ([Link.TabInfo]) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        if listeners.count == 1 { start() }
        return id
    }

    func stopListening(_ id: UUID) {
        listeners.removeValue(forKey: id)
        if listeners.isEmpty { stop() }
    }

    /// The tab with this id (`TabInfo.id`), with its window's manager.
    static func owner(of id: String) -> (TabManager, TerminalTab)? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        for manager in TabManager.all {
            if let tab = manager.tabs.first(where: { $0.id == uuid }) { return (manager, tab) }
        }
        return nil
    }

    // MARK: -

    private func start() {
        let poke: () -> Void = { [weak self] in self?.scheduleRebuild() }
        TabManager.registryChanged.sink { _ in poke() }.store(in: &fixed)
        AgentSessions.shared.changes.sink { _ in poke() }.store(in: &fixed)
        AppSettings.shared.objectWillChange.sink { _ in poke() }.store(in: &fixed)
        rebuild()
    }

    private func stop() {
        fixed.removeAll()
        perObject.removeAll()
        pending?.cancel()
        pending = nil
    }

    /// objectWillChange fires before the change lands; rebuilding after a
    /// short settle reads the new values and coalesces bursts.
    private func scheduleRebuild() {
        guard pending == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.rebuild()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle, execute: item)
    }

    private func rebuild() {
        // Re-observe the current set of windows, tabs and groups.
        perObject.removeAll()
        let poke: () -> Void = { [weak self] in self?.scheduleRebuild() }
        var list: [Link.TabInfo] = []
        for manager in TabManager.all {
            manager.objectWillChange.sink { _ in poke() }.store(in: &perObject)
            for group in manager.groups {
                group.objectWillChange.sink { _ in poke() }.store(in: &perObject)
            }
            let window = manager.window?.windowNumber ?? 0
            for tab in manager.visualOrderedTabs {
                tab.objectWillChange.sink { _ in poke() }.store(in: &perObject)
                // Only the fields shown, not the scrollbar and cell size
                // that change with every scroll.
                tab.surfaceView.$title.dropFirst().sink { _ in poke() }.store(in: &perObject)
                tab.surfaceView.$pwd.dropFirst().sink { _ in poke() }.store(in: &perObject)
                list.append(info(for: tab, in: manager, window: window))
            }
        }
        guard list != tabs else { return }
        tabs = list
        for listener in listeners.values { listener(list) }
    }

    private func info(for tab: TerminalTab, in manager: TabManager, window: Int) -> Link.TabInfo {
        let surfaceID = tab.surfaceView.agentSurfaceID
        let sessions = AgentSessions.shared
        let state = sessions.state(of: surfaceID, isBusy: tab.isBusy)
        let group = tab.groupID.flatMap { id in manager.groups.first { $0.id == id }?.name }
        return Link.TabInfo(
            id: tab.id.uuidString,
            title: tab.displayTitle,
            pwd: tab.surfaceView.pwd,
            window: window,
            group: group,
            selected: manager.selectedTabID == tab.id,
            busy: tab.isBusy,
            unread: tab.hasUnread,
            agent: sessions.sessions[surfaceID].flatMap { $0.active ? $0.source : nil },
            waiting: state == .awaitingApproval || state == .needsInput)
    }
}
