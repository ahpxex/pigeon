import PigeonLink
import SwiftUI

/// One Mac's tabs, in its sidebar order (grouped by window when it has
/// several).
struct MacView: View {
    @ObservedObject var session: MacSession

    private var windows: [Int] {
        Array(Set(session.tabs.map(\.window))).sorted()
    }

    var body: some View {
        List {
            if session.status != .connected {
                Section {
                    StatusLine(status: session.status, tabs: session.tabs.count)
                    if case .refused = session.status {
                        Button("Try Again") { session.retry() }
                    }
                }
            }
            ForEach(windows, id: \.self) { window in
                Section(windows.count > 1 ? "Window \(window + 1)" : "") {
                    ForEach(session.tabs.filter { $0.window == window }, id: \.id) { tab in
                        NavigationLink(value: AppModel.Route.tab(mac: session.id, tab: tab.id)) {
                            TabRow(tab: tab)
                        }
                    }
                }
            }
        }
        .navigationTitle(session.mac.name)
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if session.tabs.isEmpty && session.status == .connected {
                ContentUnavailableView("No Tabs", systemImage: "terminal")
            }
        }
    }
}

struct TabRow: View {
    let tab: PigeonLink.Link.TabInfo

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(tab.title.isEmpty ? "Terminal" : tab.title).lineLimit(1)
                    if tab.unread { Circle().fill(.blue).frame(width: 7, height: 7) }
                }
                if let pwd = tab.pwd {
                    Text(abbreviated(pwd)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer()
            if tab.waiting {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            } else if tab.busy {
                ProgressView().controlSize(.small)
            }
            if let agent = tab.agent {
                Text(agent).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
    }

    private func abbreviated(_ path: String) -> String {
        let parts = path.split(separator: "/")
        if parts.count >= 2, parts[0] == "Users" {
            return "~/" + parts.dropFirst(2).joined(separator: "/")
        }
        return path
    }
}
