import SwiftUI

/// The paired Macs; pairing a new one.
struct HomeView: View {
    @EnvironmentObject private var model: AppModel

    private func startPairing() {
        model.pairing = .idle
        model.showPairing = true
    }

    var body: some View {
        NavigationStack(path: $model.path) {
            List {
                ForEach(model.sessions) { session in
                    NavigationLink(value: AppModel.Route.mac(session.id)) {
                        MacRow(session: session)
                    }
                    .swipeActions {
                        Button("Forget", role: .destructive) { model.forget(session) }
                    }
                }
            }
            .overlay {
                if model.sessions.isEmpty { NoMacYet(pair: startPairing) }
            }
            .navigationTitle("Pigeon")
            // On the row of the toolbar's button, not on a row of its own
            // under it (the large title's place).
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: startPairing) {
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
                StatusLine(status: session.status, tabs: session.tabs.count, relayed: session.route == .relay)
            }
        }
        .padding(.vertical, 2)
    }
}

struct StatusLine: View {
    let status: MacSession.Status
    let tabs: Int
    var relayed = false

    var body: some View {
        switch status {
        case .idle:
            Text("Not connected").font(.caption).foregroundStyle(.secondary)
        case .connecting:
            Text("Connecting…").font(.caption).foregroundStyle(.secondary)
        case .connected:
            Text((relayed ? "Connected via relay" : "Connected") + (tabs == 1 ? " · 1 tab" : " · \(tabs) tabs"))
                .font(.caption).foregroundStyle(.green)
        case .retrying(let reason):
            Text("Reconnecting — \(reason)").font(.caption).foregroundStyle(.orange).lineLimit(2)
        case .refused(let reason):
            Text(reason).font(.caption).foregroundStyle(.red).lineLimit(3)
        }
    }
}

/// The first screen, before any Mac is paired: what Pigeon is for and
/// how to pair one.
private struct NoMacYet: View {
    let pair: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label {
                Text("No Mac yet")
            } icon: {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 88, height: 88)
                    // The app icon's shape.
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(.separator, lineWidth: 0.5))
                    .accessibilityHidden(true)
            }
        } description: {
            Text("On your Mac, open Pigeon → Settings → iPhone, turn it on and choose "
                 + "Pair an iPhone. Then scan the code here.")
        } actions: {
            Button("Pair a Mac", action: pair)
                .buttonStyle(.borderedProminent)
        }
    }
}
