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

/// Markdown blocks as SwiftUI text: headings, lists, code, quotes,
/// tables (as written, monospaced) and paragraphs with inline markup.
struct MarkdownDocument: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(blocks.indices, id: \.self) { index in
                block(blocks[index])
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func block(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            inline(text)
                .font(.system(size: level == 1 ? 16 : level == 2 ? 14 : 13, weight: .bold))
                .padding(.top, level <= 2 ? 4 : 2)
        case .listItem(let depth, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 14, alignment: .trailing)
                inline(text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 12))
            .padding(.leading, CGFloat(depth) * 16)
        case .code(let code), .table(let code):
            Text(code)
                .font(.system(size: 11, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 5).fill(.primary.opacity(0.06)))
        case .quote(let text):
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1).fill(.secondary.opacity(0.5)).frame(width: 3)
                inline(text).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 12))
        case .paragraph(let text):
            inline(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider()
        }
    }

    /// Emphasis and `code`; the text as written when it isn't valid
    /// inline Markdown. This is something to approve, so nothing may hide
    /// behind a label: links and images aren't clickable and show their
    /// target after the text (an image would otherwise show only its alt
    /// text). Inline HTML stays literal text in this parser.
    private func inline(_ text: String) -> Text {
        guard var attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return Text(text) }
        let links = attributed.runs[\.link].compactMap { url, range in
            url.map { (range, $0.absoluteString) }
        }
        for (range, target) in links.reversed() {
            attributed[range].link = nil
            attributed.insert(Self.target(target), at: range.upperBound)
        }
        let images = attributed.runs[\.imageURL].compactMap { url, range in
            url.map { (range, "image: " + $0.absoluteString) }
        }
        for (range, target) in images.reversed() {
            attributed[range].imageURL = nil
            attributed.insert(Self.target(target), at: range.upperBound)
        }
        return Text(attributed)
    }

    private static func target(_ url: String) -> AttributedString {
        var shown = AttributedString(" (\(VisibleText.oneLine(url)))")
        shown.foregroundColor = .secondary
        return shown
    }
}
