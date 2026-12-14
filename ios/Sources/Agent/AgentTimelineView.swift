import PigeonLink
import PigeonText
import SwiftUI

/// The agent's work as it happened, read from its transcript on the Mac:
/// what was asked, what the agent said, the tools it ran (tap one for its
/// input, output or diff), and what happened along the way. One row per
/// timeline item, except that thinking in a row folds into one line.
struct TimelineRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case item(LinkAgent.Item)
        case thoughts(Int)
    }

    let id: String
    let kind: Kind

    static func rows(_ items: [LinkAgent.Item]) -> [TimelineRow] {
        var rows: [TimelineRow] = []
        for item in items {
            switch item.content {
            case .unknown:
                continue
            case .thinking:
                if case .thoughts(let count)? = rows.last?.kind {
                    rows[rows.count - 1] = TimelineRow(id: rows[rows.count - 1].id, kind: .thoughts(count + 1))
                } else {
                    rows.append(TimelineRow(id: item.id, kind: .thoughts(1)))
                }
            default:
                rows.append(TimelineRow(id: item.id, kind: .item(item)))
            }
        }
        return rows
    }
}

struct TimelineRowView: View {
    let row: TimelineRow
    /// The agent is in a turn: a tool without a result is still running
    /// (otherwise it never got one).
    let live: Bool
    @ObservedObject var chat: AgentChatModel

    var body: some View {
        switch row.kind {
        case .thoughts(let count):
            Label(count == 1 ? "Thought" : "Thought ×\(count)", systemImage: "brain")
                .font(.caption).foregroundStyle(.tertiary)
        case .item(let item):
            switch item.content {
            case .prompt(let text):
                PromptBubble(text: text, note: nil)
            case .text(let markdown):
                MarkdownDocument(markdown: markdown, size: 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .tool(let tool):
                ToolRow(tool: tool, live: live, expanded: chat.expanded.contains(item.id)) {
                    chat.toggleExpanded(item.id)
                }
            case .notice(let text):
                NoticeRow(text: text)
            case .thinking, .unknown:
                EmptyView()
            }
        }
    }
}

private struct NoticeRow: View {
    let text: String

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            line
            Text(text)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(6)
                .layoutPriority(1)
            line
        }
        .padding(.vertical, 2)
    }

    private var line: some View {
        Rectangle().fill(Color.secondary.opacity(0.25)).frame(height: 1).frame(minWidth: 12)
    }
}

/// A tool call: its name and one line (the command, the file), what the
/// agent said it's for; tapped, everything the Mac sent about it.
private struct ToolRow: View {
    let tool: LinkAgent.Tool
    let live: Bool
    let expanded: Bool
    let toggle: () -> Void

    private var hasMore: Bool { tool.detail != nil || tool.output != nil || !(tool.diff ?? []).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    status.frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(tool.name).font(.footnote.weight(.semibold))
                            if let (added, removed) = Self.counts(tool.diff) {
                                Text("+\(added)").foregroundStyle(.green)
                                    + Text(" −\(removed)").foregroundStyle(.red)
                            }
                        }
                        .font(.caption.monospacedDigit())
                        if !tool.summary.isEmpty {
                            Text(tool.summary)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(expanded ? nil : 2)
                        }
                        if let purpose = tool.purpose {
                            Text(purpose).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    Spacer(minLength: 0)
                    if hasMore {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasMore)
            if expanded {
                if let detail = tool.detail { ClippedText(clipped: detail) }
                if let diff = tool.diff, !diff.isEmpty { DiffView(hunks: diff) }
                if let output = tool.output { ClippedText(clipped: output, failed: tool.status == .failed) }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground).opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var status: some View {
        switch tool.status {
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green.opacity(0.8))
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .running where live:
            ProgressView().controlSize(.mini)
        case .running:
            Image(systemName: "circle.dashed").foregroundStyle(.tertiary)
                .accessibilityLabel("No result")
        }
    }

    static func counts(_ hunks: [LinkAgent.Hunk]?) -> (Int, Int)? {
        guard let hunks, !hunks.isEmpty else { return nil }
        let lines = hunks.flatMap(\.lines)
        return (lines.filter { $0.hasPrefix("+") }.count, lines.filter { $0.hasPrefix("-") }.count)
    }
}

/// Text the Mac may have cut: its start, how much was left out, its end.
private struct ClippedText: View {
    let clipped: LinkAgent.Clipped
    var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(clipped.head)
            if clipped.omitted > 0 {
                Text("… \(clipped.omitted.formatted()) characters left out …")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            if let tail = clipped.tail { Text(tail) }
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(failed ? Color.red : Color.primary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color(.systemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct DiffView: View {
    let hunks: [LinkAgent.Hunk]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(hunks.indices, id: \.self) { index in
                let hunk = hunks[index]
                if hunk.oldStart > 0 || index > 0 {
                    Text("@@ \(hunk.oldStart) → \(hunk.newStart) @@")
                        .foregroundStyle(.tertiary).padding(.vertical, 2)
                }
                ForEach(hunk.lines.indices, id: \.self) { line in
                    let text = hunk.lines[line]
                    Text(text.isEmpty ? " " : text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Self.tint(text))
                }
                if hunk.omitted > 0 {
                    Text("… \(hunk.omitted) more line\(hunk.omitted == 1 ? "" : "s")")
                        .foregroundStyle(.tertiary).padding(.vertical, 2)
                }
            }
        }
        .font(.system(.caption2, design: .monospaced))
        .textSelection(.enabled)
        .padding(8)
        .background(Color(.systemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }

    private static func tint(_ line: String) -> Color {
        if line.hasPrefix("+") { return .green.opacity(0.15) }
        if line.hasPrefix("-") { return .red.opacity(0.15) }
        return .clear
    }
}
