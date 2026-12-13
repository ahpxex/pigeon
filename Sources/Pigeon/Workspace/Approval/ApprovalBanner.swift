import AppKit
import SwiftUI

/// A coding agent in this tab is waiting on the user and Pigeon holds the
/// request (PermissionBroker, while Remote Control or the iPhone link is
/// on): a tool to approve, Claude Code's questions to answer, or its plan
/// to approve. Answer here, remotely with the `pigeon` CLI or a paired
/// iPhone, or hand it back to the agent's own prompt. Floats at the top
/// so it never covers the agent's own dialog at the bottom of the screen
/// (Claude Code keeps showing it meanwhile).
///
/// No keyboard shortcuts: the terminal keeps keyboard focus, and Enter
/// must keep going to the terminal. Only a question's text field takes
/// focus, when clicked, and gives it back to the terminal afterwards.
struct ApprovalBanner: View {
    let surfaceID: String
    @ObservedObject private var broker = PermissionBroker.shared

    var body: some View {
        let requests = broker.requests(for: surfaceID)
        if let request = requests.first {
            let more = requests.count - 1
            Group {
                switch request.kind {
                case .tool:
                    ToolApprovalCard(request: request, more: more)
                case .questions(let form):
                    QuestionCard(request: request, form: form, more: more)
                case .plan(let plan):
                    PlanCard(request: request, plan: plan, more: more)
                }
            }
            // Fresh card state (picks, typed text) for every request.
            .id(request.id)
            .padding(12)
            .frame(maxWidth: 600)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ApprovalStyle.accent(request.kind).opacity(0.5)))
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
            .padding(.top, 8)
            .padding(.horizontal, 16)
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityIdentifier("approvalBanner")
        }
    }
}

enum ApprovalStyle {
    static func accent(_ kind: PermissionBroker.Request.Kind) -> Color {
        switch kind {
        case .tool: return .orange
        case .questions: return .blue
        case .plan: return .purple
        }
    }

    static func agentName(_ source: String) -> String {
        ActivityHooks.Source(rawValue: source)?.displayName ?? "The agent"
    }

    /// Give the keyboard back to the terminal of the request's tab, after
    /// a text field in the banner had it.
    @MainActor
    static func refocusTerminal(surfaceID: String) {
        guard let view = TabManager.tab(agentSurfaceID: surfaceID)?.surfaceView,
              let window = view.window
        else { return }
        window.makeFirstResponder(view)
    }
}

/// The card's first line: icon, what is asked, and how many more wait.
struct ApprovalHeader: View {
    let kind: PermissionBroker.Request.Kind
    let symbol: String
    let title: String
    let more: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(ApprovalStyle.accent(kind))
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            if more > 0 {
                Text("+\(more) more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The request id, for answering it remotely.
struct ApprovalID: View {
    let request: PermissionBroker.Request
    let help: String

    var body: some View {
        Text(request.id)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .help(help)
    }
}

/// A tool the agent wants to run: its whole input, Allow / Deny.
struct ToolApprovalCard: View {
    let request: PermissionBroker.Request
    let more: Int
    @ObservedObject private var broker = PermissionBroker.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ApprovalHeader(
                kind: request.kind, symbol: "hand.raised.fill",
                title: "\(ApprovalStyle.agentName(request.source)) wants to use \(request.tool)",
                more: more)
            if !request.input.isEmpty {
                // The whole input, scrollable — never truncated, since
                // it is exactly what Allow approves.
                ScrollView {
                    Text(request.input)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.06)))
                if isLong(request.input) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.to.line")
                            .foregroundStyle(.orange)
                        Text("Long input (\(request.input.count) characters) — scroll to "
                            + "read all of it before allowing.")
                            .foregroundStyle(.primary)
                    }
                    .font(.system(size: 11, weight: .semibold))
                }
            }
            if let description = request.description {
                Text(description)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Deny") {
                    broker.resolve(id: request.id, decision: .deny(reason: nil), by: .pigeon)
                }
                .driverFrame("approval.deny")
                Button("Answer in Terminal") {
                    broker.resolve(id: request.id, decision: .release, by: .pigeon)
                }
                .help("Hand the question back to the agent's own prompt")
                Spacer()
                if request.allowIsIgnored {
                    // An unreadable question/plan: Claude Code ignores a
                    // bare allow, so the terminal is the place to answer.
                    ApprovalID(request: request, help: "Answer in the terminal")
                } else {
                    ApprovalID(request: request, help: "Remote: pigeon approve \(request.id)")
                    Button("Allow") {
                        broker.resolve(id: request.id, decision: .allow, by: .pigeon)
                    }
                    .buttonStyle(.borderedProminent)
                    .driverFrame("approval.allow")
                }
            }
            .controlSize(.small)
        }
    }

    /// More than the scroll area shows at once (~8 lines of ~70 columns).
    private func isLong(_ input: String) -> Bool {
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false)
        let wrapped = lines.reduce(0) { $0 + max(1, ($1.count + 69) / 70) }
        return wrapped > 8
    }
}
