import SwiftUI

/// The paired Macs; pairing a new one.
struct HomeView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack(path: $model.path) {
            List {
                if model.sessions.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No Mac yet").font(.headline)
                            Text("On your Mac, open Pigeon → Settings → iPhone, turn it on and choose "
                                 + "Pair an iPhone. Then scan the code here.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
                ForEach(model.sessions) { session in
                    NavigationLink(value: AppModel.Route.mac(session.id)) {
                        MacRow(session: session)
                    }
                    .swipeActions {
                        Button("Forget", role: .destructive) { model.forget(session) }
                    }
                }
            }
            .navigationTitle("Pigeon")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.pairing = .idle
                        model.showPairing = true
                    } label: {
                        Label("Pair a Mac", systemImage: "plus")
                    }
                }
            }
            .navigationDestination(for: AppModel.Route.self) { route in
                switch route {
                case .mac(let id):
                    if let session = model.session(id) { MacView(session: session) }
                case .tab(let mac, let tab):
                    if let session = model.session(mac) {
                        // A screen per tab: switching tabs replaces the last
                        // path entry, and SwiftUI would otherwise reuse the
                        // screen — with the previous tab's state objects.
                        TerminalScreen(session: session, tabID: tab).id(tab)
                    }
                }
            }
        }
        .sheet(isPresented: $model.showPairing, onDismiss: {
            // Dismissed without an answer: the offered code is declined.
            if case .confirm = model.pairing { model.pairing = .idle }
        }) {
            PairingView()
        }
    }
}

struct MacRow: View {
    @ObservedObject var session: MacSession

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.mac.name).font(.body)
                StatusLine(status: session.status, tabs: session.tabs.count)
            }
        }
        .padding(.vertical, 2)
    }
}

struct StatusLine: View {
    let status: MacSession.Status
    let tabs: Int

    var body: some View {
        switch status {
        case .idle:
            Text("Not connected").font(.caption).foregroundStyle(.secondary)
        case .connecting:
            Text("Connecting…").font(.caption).foregroundStyle(.secondary)
        case .connected:
            Text(tabs == 1 ? "Connected · 1 tab" : "Connected · \(tabs) tabs")
                .font(.caption).foregroundStyle(.green)
        case .retrying(let reason):
            Text("Reconnecting — \(reason)").font(.caption).foregroundStyle(.orange).lineLimit(2)
        case .refused(let reason):
            Text(reason).font(.caption).foregroundStyle(.red).lineLimit(3)
        }
    }
}
