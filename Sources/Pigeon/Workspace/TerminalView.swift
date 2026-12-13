import AppKit
import SwiftGitX
import SwiftUI

/// Root view of the main window: vertical tab sidebar + terminal area,
/// all painted with the terminal's configured background color so the
/// window reads as a single surface.
struct TerminalView: View {
    @EnvironmentObject private var ghostty: Ghostty.App

    var body: some View {
        content
            .background(SettingsOpener())
            .background(NewWindowBridge())
    }

    @ViewBuilder
    private var content: some View {
        switch ghostty.readiness {
        case .loading:
            ProgressView()
                .frame(minWidth: 400, minHeight: 300)
        case .error(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                Text("libghostty failed to start")
                    .font(.headline)
                Text(message)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 400, minHeight: 300)
            .padding()
        case .ready:
            TerminalWorkspace()
        }
    }
}

/// Owns one window's tab manager (and through it the window's sidebar
/// state). Instantiated per WindowGroup scene, so every window gets its
/// own set of tabs.
struct TerminalWorkspace: View {
    @StateObject private var tabManager = TabManager()

    var body: some View {
        WorkspaceLayout(tabManager: tabManager, workspace: tabManager.workspace)
            .environmentObject(tabManager)
            .environmentObject(tabManager.workspace)
    }
}

private struct WorkspaceLayout: View {
    @EnvironmentObject private var ghostty: Ghostty.App
    @ObservedObject var tabManager: TabManager
    @ObservedObject var workspace: WorkspaceState

    @State private var paletteOpen = false
    @State private var historyOpen = false
    @State private var browserURL: URL?
    @State private var browserPreviewURL: URL?
    /// One per open request: the browser's tree, selection and search are
    /// view state, so a request arriving while it is already open (another
    /// root, another file to preview) needs a fresh browser.
    @State private var browserRequest = UUID()
    /// Browser sheet size at open time, proportional to the window
    /// (slightly smaller, so the sheet reads as "of this window").
    @State private var browserSize = CGSize(width: 720, height: 520)
    /// Git workspace sheet: repository root of the launching tab.
    @State private var gitURL: URL?

    var body: some View {
        HStack(spacing: 0) {
            if !workspace.sidebarCollapsed {
                TabSidebar()
                    .frame(width: workspace.sidebarWidth)
                    .overlay(alignment: .trailing) { SidebarResizeHandle() }
                    .transition(.move(edge: .leading))
            }

            ZStack {
                ForEach(tabManager.tabs) { tab in
                    ZStack {
                        TerminalSurface(
                            surfaceView: tab.surfaceView,
                            isActive: tab.id == tabManager.selectedTabID)
                        // Highlights share the surface's coordinate space;
                        // the ZStack keeps them aligned exactly.
                        SearchHighlights(model: tab.search)
                    }
                    .overlay(alignment: .topTrailing) {
                        TabSearchBar(search: tab.search)
                    }
                    .overlay(alignment: .top) {
                        ApprovalBanner(surfaceID: tab.surfaceView.agentSurfaceID)
                    }
                    .overlay {
                        // Floating jump-to-bottom pill when scrolled up.
                        if tab.id == tabManager.selectedTabID {
                            ScrollToBottomButton(tab: tab)
                        }
                    }
                    .opacity(tab.id == tabManager.selectedTabID ? 1 : 0)
                    .allowsHitTesting(tab.id == tabManager.selectedTabID)
                }
            }
            .overlay(alignment: .top) {
                // Agent message history (cmd+L): palette-style overlay,
                // click/enter to jump the scrollback to that message.
                if historyOpen, let selected = tabManager.selectedTab {
                    let outline = AgentOutlineStore.outline(
                        for: selected.surfaceView.agentSurfaceID)
                    ZStack {
                        Color.black.opacity(0.28)
                            .ignoresSafeArea()
                            .onTapGesture { historyOpen = false }
                        AgentMessageHistory(
                            outline: outline, tab: selected,
                            onClose: { historyOpen = false })
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            // Breathing room between the text grid and the window edges;
            // the padding shows the same background so it stays seamless.
            // With the sidebar collapsed the traffic lights float over the
            // terminal, so push the first line below them.
            .padding(EdgeInsets(
                top: workspace.sidebarCollapsed ? 40 : 14,
                leading: workspace.sidebarCollapsed ? 12 : 10,
                bottom: 0,
                trailing: 12))
            .frame(minWidth: 200, maxWidth: .infinity, minHeight: 100, maxHeight: .infinity)
        }
        .overlay(alignment: .topLeading) {
            if workspace.sidebarCollapsed {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        workspace.toggleSidebar()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13))
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(ghostty.foregroundColor.opacity(0.5))
                // Clear of the traffic lights on the left.
                .padding(.leading, 82)
                .padding(.top, 6)
                .accessibilityIdentifier("expandSidebarButton")
            }
        }
        .overlay(alignment: .top) {
            // Active tab identity, centered like a native window title.
            if workspace.sidebarCollapsed, let tab = tabManager.selectedTab {
                CollapsedTabTitle(tab: tab, surfaceView: tab.surfaceView)
                    .padding(.top, 11)
            }
        }
        .background(ghostty.backgroundColor.opacity(ghostty.backgroundOpacity))
        .background(WindowTransparencyConfigurator(opacity: ghostty.backgroundOpacity))
        .background(WindowBridge(tabManager: tabManager))
        .overlay {
            if paletteOpen {
                PaletteOverlay(tabManager: tabManager, isPresented: $paletteOpen)
            }
        }
        .sheet(isPresented: Binding(
            get: { browserURL != nil },
            set: {
                if !$0 {
                    browserURL = nil
                    browserPreviewURL = nil
                }
            })) {
            if let url = browserURL {
                FileBrowser(
                    rootURL: url,
                    preferredSize: browserSize,
                    initialSelectionURL: browserPreviewURL)
                    .id(browserRequest)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pigeonOpenPalette)) { note in
            guard handles(note) else { return }
            paletteOpen.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pigeonOpenMessageHistory)) { note in
            guard handles(note) else { return }
            historyOpen.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pigeonOpenFileBrowser)) { note in
            guard handles(note) else { return }
            // The palette action carries an explicit URL; the surface's
            // cmd+J shortcut doesn't know the tab's pwd, so default to
            // the selected tab's working directory here.
            browserURL = note.userInfo?["url"] as? URL
                ?? tabManager.selectedTab?.surfaceView.pwd.map(URL.init(fileURLWithPath:))
                ?? FileManager.default.homeDirectoryForCurrentUser
            browserPreviewURL = note.userInfo?["previewURL"] as? URL
            browserRequest = UUID()
            browserSize = Self.browserSize(for: tabManager.window)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pigeonOpenGit)) { note in
            guard handles(note) else { return }
            // Root at the selected tab's repository, walking up from its
            // cwd; not a repo (or no tab) = ignore.
            if let url = tabManager.selectedTab?.surfaceView.pwd
                .flatMap(Self.gitRoot(of:)) {
                gitURL = url
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pigeonCloseGit)) { _ in
            gitURL = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .pigeonCloseFileBrowser)) { _ in
            browserURL = nil
            browserPreviewURL = nil
        }
        .sheet(isPresented: Binding(
            get: { gitURL != nil },
            set: { if !$0 { gitURL = nil } })) {
            if let url = gitURL {
                GitWorkspace(
                    repoURL: url,
                    preferredSize: Self.browserSize(for: tabManager.window))
            }
        }
        .ignoresSafeArea()
        .frame(minWidth: 400, minHeight: 300)
    }
}

/// The palette floating over a dimmed workspace: click outside (or
/// escape) dismisses it.
private struct PaletteOverlay: View {
    @ObservedObject var tabManager: TabManager
    @Binding var isPresented: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture { isPresented = false }
            CommandPalette(tabManager: tabManager, onClose: { isPresented = false })
                .padding(.top, 90)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

}

extension WorkspaceLayout {
    /// UI-local commands are broadcast through NotificationCenter, but
    /// their presentation belongs to one window. Surface shortcuts carry
    /// their originating view; menu commands target the key window.
    private func handles(_ notification: Notification) -> Bool {
        if let surface = notification.object as? Ghostty.SurfaceView {
            return tabManager.tabs.contains { $0.surfaceView === surface }
        }
        return TabManager.forKeyWindow === tabManager
    }

    /// ~3/4 of the window, clamped to sane minimums; the sheet centers
    /// itself over its presenting window.
    static func browserSize(for window: NSWindow?) -> CGSize {
        guard let frame = window?.frame else { return CGSize(width: 720, height: 520) }
        return CGSize(
            width: max(640, frame.width * 0.75),
            height: max(420, frame.height * 0.78))
    }

    /// Repository root containing a path, or nil when not inside a git
    /// repo. Uses SwiftGitX's discovery so submodule/worktree layouts
    /// behave like on the command line.
    /// The working-tree root of the repository containing `path`.
    /// `Repository.path` is the .git directory; the sheet's relative
    /// paths (and its title) are rooted at the working tree. A bare
    /// repository has no working tree to show, so it's nil like a
    /// non-repository.
    static func gitRoot(of path: String) -> URL? {
        guard let repository = try? Repository.open(at: URL(fileURLWithPath: path)),
              let root = try? repository.workingDirectory
        else { return nil }
        return root.standardizedFileURL
    }
}

/// Find bar for one tab, shown only while its search is open.
private struct TabSearchBar: View {
    @ObservedObject var search: TerminalSearchModel

    var body: some View {
        if search.isOpen {
            SearchBar(model: search)
        }
    }
}

/// Active tab identity shown in the header strip while the sidebar is
/// collapsed: the tab's OpenMoji icon plus its display title (which
/// follows the user's label-style setting, folder name or full path).
private struct CollapsedTabTitle: View {
    @ObservedObject var tab: TerminalTab
    @ObservedObject var surfaceView: Ghostty.SurfaceView

    @EnvironmentObject private var ghostty: Ghostty.App
    // displayTitle depends on the label-style setting; observe it so the
    // header follows changes live like the sidebar rows do.
    @ObservedObject private var settings = AppSettings.shared

    init(tab: TerminalTab, surfaceView: Ghostty.SurfaceView) {
        self.tab = tab
        self.surfaceView = surfaceView
    }

    var body: some View {
        HStack(spacing: 6) {
            if let icon = TabIcon.image(for: tab.iconCode) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 15, height: 15)
            }
            Text(tab.displayTitle)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(ghostty.foregroundColor.opacity(0.6))
        }
        .frame(maxWidth: 380)
        .help(surfaceView.pwd ?? surfaceView.title)
        .accessibilityIdentifier("collapsedTabTitle")
    }
}

/// background-opacity < 1 needs the NSWindow itself to be non-opaque;
/// SwiftUI has no API for that, so reach the window through a hosted view.
private struct WindowTransparencyConfigurator: NSViewRepresentable {
    let opacity: Double

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { configure(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { configure(nsView.window) }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        let translucent = opacity < 0.999
        if window.isOpaque == translucent {
            window.isOpaque = !translucent
            window.backgroundColor = translucent ? .clear : nil
            window.invalidateShadow()
        }
    }
}

/// Invisible bridge that exposes SwiftUI's openWindow action to AppKit
/// land (ghostty's new_window action, the driver). Every window hosts
/// one; the shared claim set makes exactly one act per request.
private struct NewWindowBridge: View {
    @Environment(\.openWindow) private var openWindow
    @MainActor private static var claimed = Set<UUID>()

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .pigeonNewWindow)) { note in
                guard let id = note.userInfo?["id"] as? UUID,
                      !Self.claimed.contains(id)
                else { return }
                Self.claimed.insert(id)
                openWindow(id: "main")
            }
    }
}

/// Invisible bridge that exposes SwiftUI's openSettings action to AppKit
/// land (ghostty actions, the driver) via a notification. Every window
/// hosts one; like NewWindowBridge, the shared claim set makes exactly
/// one act per request (Ghostty.App.openSettingsWindow).
private struct SettingsOpener: View {
    @MainActor private static var claimed = Set<UUID>()

    /// True for the first opener to see this request.
    @MainActor static func claim(_ note: Notification) -> Bool {
        guard let id = note.userInfo?["id"] as? UUID, !claimed.contains(id) else { return false }
        claimed.insert(id)
        return true
    }

    var body: some View {
        if #available(macOS 14.0, *) {
            SettingsOpenerModern()
        } else {
            Color.clear
                .frame(width: 0, height: 0)
                .onReceive(NotificationCenter.default.publisher(for: .pigeonOpenSettings)) { note in
                    guard Self.claim(note) else { return }
                    _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
        }
    }
}

@available(macOS 14.0, *)
private struct SettingsOpenerModern: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .pigeonOpenSettings)) { note in
                guard SettingsOpener.claim(note) else { return }
                openSettings()
            }
    }
}
