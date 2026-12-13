import PigeonText
import SwiftUI

/// Claude Code wants to leave plan mode: the plan, rendered as a document,
/// with Approve Plan / Keep Planning. Approving echoes the tool input back
/// (a bare allow is ignored for ExitPlanMode).
struct PlanCard: View {
    let request: PermissionBroker.Request
    let plan: PlanReview
    let more: Int
    @ObservedObject private var broker = PermissionBroker.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ApprovalHeader(
                kind: request.kind, symbol: "list.bullet.clipboard.fill",
                title: "\(ApprovalStyle.agentName(request.source)) has a plan ready",
                more: more)
            if let markdown = plan.markdown {
                ScrollView {
                    MarkdownDocument(blocks: MarkdownBlock.parse(VisibleText.visible(markdown)))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 380)
                .fixedSize(horizontal: false, vertical: true)
                .background(RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.05)))
            } else {
                Text("Claude Code sent no plan text — it asks to leave plan mode and start working.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            if let allowedPrompts = plan.allowedPrompts {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Also requests these prompts (deprecated; Claude Code says it ignores them):")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(VisibleText.visible(allowedPrompts))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            if let path = plan.filePath {
                Text(VisibleText.oneLine(path))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(VisibleText.oneLine(path))
            }
            HStack {
                Button("Keep Planning") {
                    broker.resolve(id: request.id, decision: .deny(reason: nil), by: .pigeon)
                }
                .help("Claude stays in plan mode and asks what to change")
                .driverFrame("approval.keepPlanning")
                Button("Answer in Terminal") {
                    broker.resolve(id: request.id, decision: .release, by: .pigeon)
                }
                .help("Hand the plan back to the agent's own prompt (more options, feedback)")
                Spacer()
                ApprovalID(request: request, help: "Remote: pigeon approve \(request.id)")
                Button("Approve Plan") {
                    broker.resolve(id: request.id, decision: .allow, by: .pigeon)
                }
                .buttonStyle(.borderedProminent)
                .driverFrame("approval.approvePlan")
            }
            .controlSize(.small)
        }
    }
}
