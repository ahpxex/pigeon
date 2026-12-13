import PigeonLink
import SwiftUI

/// A Mac tab, full screen: a coding agent's tab as a chat (AgentChatView)
/// or the mirrored terminal — switchable — plus a way to switch tabs.
struct TerminalScreen: View {
    @ObservedObject var session: MacSession
    let tabID: String
    @EnvironmentObject private var model: AppModel
    @StateObject private var chat: AgentChatModel
    @AppStorage(TerminalLayout.defaultsKey(agent: false)) private var shellLayout = TerminalLayout.fit.rawValue
    @AppStorage(TerminalLayout.defaultsKey(agent: true)) private var agentLayout = TerminalLayout.grid.rawValue

    /// The layout picked for this kind of tab (TerminalLayout).
    private var layout: Binding<String> { isAgentTab ? $agentLayout : $shellLayout }

    init(session: MacSession, tabID: String) {
        self.session = session
        self.tabID = tabID
        _chat = StateObject(wrappedValue: AgentChatModel(session: session, tabID: tabID))
    }

    private var tab: PigeonLink.Link.TabInfo? { session.tabs.first { $0.id == tabID } }

    /// A coding agent reported from this tab (now, or earlier in the
    /// session the chat still shows).
    private var isAgentTab: Bool { tab?.agent != nil || chat.view.status.source != nil }

    var body: some View {
        // In a container of its own: switching between chat and terminal
        // replaces `content`, and must not look like the screen leaving.
        ZStack { content }
            .onAppear { chat.appear() }
            .onDisappear { chat.disappear() }
            .navigationTitle(tab?.title ?? "Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isAgentTab {
                    ToolbarItem(placement: .principal) {
                        Picker("View", selection: Binding(
                            get: { chat.shownMode(agentTab: true) },
                            set: { chat.mode = $0 })) {
                            Text("Chat").tag(AgentChatModel.Mode.chat)
                            Text("Terminal").tag(AgentChatModel.Mode.terminal)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 190)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        ForEach(session.tabs, id: \.id) { other in
                            Button {
                                guard other.id != tabID else { return }
                                model.path = model.path.dropLast() + [.tab(mac: session.id, tab: other.id)]
                            } label: {
                                if other.id == tabID {
                                    Label(other.title, systemImage: "checkmark")
                                } else {
                                    Text(other.title)
                                }
                            }
                        }
                        Divider()
                        if chat.shownMode(agentTab: isAgentTab) == .terminal {
                            Picker("Layout", selection: layout) {
                                Label("Fit to Phone", systemImage: "text.alignleft")
                                    .tag(TerminalLayout.fit.rawValue)
                                Label("Mac Layout", systemImage: "squareshape.split.3x3")
                                    .tag(TerminalLayout.grid.rawValue)
                            }
                        }
                        Button("Show on Mac", systemImage: "macwindow") {
                            session.send(.select(tab: tabID))
                        }
                    } label: {
                        Image(systemName: "rectangle.stack")
                    }
                }
            }
            .overlay(alignment: .top) {
                if session.status != .connected {
                    StatusLine(status: session.status, tabs: session.tabs.count)
                        .padding(8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                } else if tab == nil, !session.tabs.isEmpty {
                    Text("This tab was closed on the Mac.")
                        .font(.callout).padding(8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                }
            }
            .overlay(alignment: .bottom) {
                if let notice = session.notice {
                    Text(notice)
                        .font(.footnote).padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding()
                        .task {
                            try? await Task.sleep(nanoseconds: 4_000_000_000)
                            if session.notice == notice { session.notice = nil }
                        }
                }
            }
    }
}

extension TerminalScreen {
    @ViewBuilder
    private var content: some View {
        switch chat.shownMode(agentTab: isAgentTab) {
        case .chat:
            AgentChatView(chat: chat) { chat.mode = .terminal }
        case .terminal:
            TerminalRepresentable(session: session, tabID: tabID,
                                  layout: TerminalLayout(rawValue: layout.wrappedValue)
                                      ?? TerminalLayout.standard(agent: isAgentTab),
                                  layoutDefaultsKey: TerminalLayout.defaultsKey(agent: isAgentTab))
                .id(tabID)
                .ignoresSafeArea(.container, edges: .bottom)
                .background(Color.black)
        }
    }
}

struct TerminalRepresentable: UIViewRepresentable {
    let session: MacSession
    let tabID: String
    let layout: TerminalLayout
    let layoutDefaultsKey: String

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(session: session, tabID: tabID)
        view.backgroundColor = .black
        view.preferredLayout = layout
        view.layoutDefaultsKey = layoutDefaultsKey
        view.attach()
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        view.preferredLayout = layout
        view.layoutDefaultsKey = layoutDefaultsKey
    }

    static func dismantleUIView(_ view: TerminalView, coordinator: ()) {
        view.detach()
    }
}
