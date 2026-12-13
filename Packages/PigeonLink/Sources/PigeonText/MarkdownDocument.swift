import SwiftUI

/// Markdown blocks as SwiftUI text: headings, lists, code, quotes,
/// tables (as written, monospaced) and paragraphs with inline markup.
/// The Mac's plan card and the phone's chat and plan views share it, so
/// both follow the same rules for what may be hidden (nothing).
public struct MarkdownDocument: View {
    let blocks: [MarkdownBlock]
    /// Body text size in points; headings and code scale from it.
    let size: CGFloat

    public init(blocks: [MarkdownBlock], size: CGFloat = 12) {
        self.blocks = blocks
        self.size = size
    }

    public init(markdown: String, size: CGFloat = 12) {
        self.init(blocks: MarkdownBlock.parse(markdown), size: size)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: size / 2) {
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
                .font(.system(size: size + (level == 1 ? 4 : level == 2 ? 2 : 1), weight: .bold))
                .padding(.top, level <= 2 ? size / 3 : size / 6)
        case .listItem(let depth, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: size / 2) {
                Text(marker)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: size + 2, alignment: .trailing)
                inline(text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: size))
            .padding(.leading, CGFloat(depth) * size * 4 / 3)
        case .code(let code), .table(let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: size - 1, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(size * 2 / 3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(.primary.opacity(0.06)))
        case .quote(let text):
            HStack(spacing: size * 2 / 3) {
                RoundedRectangle(cornerRadius: 1).fill(.secondary.opacity(0.5)).frame(width: 3)
                inline(text).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: size))
        case .paragraph(let text):
            inline(text)
                .font(.system(size: size))
                .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider()
        }
    }

    /// Emphasis and `code`; the text as written when it isn't valid
    /// inline Markdown. Nothing may hide behind a label: links and images
    /// aren't clickable and show their target after the text (an image
    /// would otherwise show only its alt text). Inline HTML stays literal
    /// text in this parser.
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
