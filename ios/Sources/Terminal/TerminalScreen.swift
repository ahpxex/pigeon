import PigeonLink
import SwiftUI

/// A Mac tab, full screen: the mirrored terminal plus a way to switch tabs.
struct TerminalScreen: View {
    @ObservedObject var session: MacSession
    let tabID: String
    @EnvironmentObject private var model: AppModel

    private var tab: PigeonLink.Link.TabInfo? { session.tabs.first { $0.id == tabID } }

    var body: some View {
        TerminalRepresentable(session: session, tabID: tabID)
            .id(tabID)
            .ignoresSafeArea(.container, edges: .bottom)
            .background(Color.black)
            .navigationTitle(tab?.title ?? "Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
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

struct TerminalRepresentable: UIViewRepresentable {
    let session: MacSession
    let tabID: String

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(session: session, tabID: tabID)
        view.backgroundColor = .black
        view.attach()
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {}

    static func dismantleUIView(_ view: TerminalView, coordinator: ()) {
        view.detach()
    }
}
