import AppKit
import SwiftGitX
import SwiftUI

/// Git sheet: one unified left column (working-tree changes on top,
/// commit history below — the graph), diff on the right, draggable
/// split between them.
struct GitChangesPane: View {
    @ObservedObject var model: GitRepoModel

    @State private var listWidth: CGFloat?
    /// Vertical split between the changes panel and the history panel
    /// in the left column.
    @State private var changesHeight: CGFloat?
    /// The working-tree entry whose discard is awaiting confirmation.
    @State private var pendingDiscard: StatusEntry?

    private var effectiveListWidth: CGFloat {
        listWidth ?? 320
    }

    private var effectiveChangesHeight: CGFloat {
        changesHeight ?? 300
    }

    var body: some View {
        HStack(spacing: 0) {
            leftColumn
                .frame(width: effectiveListWidth)

            // Draggable divider between list and diff.
            Color.clear
                .frame(width: 10)
                .contentShape(Rectangle())
                .overlay {
                    Rectangle().fill(.quaternary).frame(width: 1)
                }
                .onHover { hovering in
                    if hovering {
                        NSCursor.resizeLeftRight.set()
                    } else if NSCursor.current == NSCursor.resizeLeftRight {
                        NSCursor.arrow.set()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .named("git-split"))
                        .onChanged { value in
                            listWidth = min(
                                max(220, value.location.x),
                                560)
                        })

            GitDiffView(
                patch: model.patch,
                title: model.selectedPath,
                fileExtension: (model.selectedPath as NSString?)?.pathExtension)
                .equatable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .coordinateSpace(name: "git-split")
        .confirmationDialog(
            discardTitle,
            isPresented: Binding(
                get: { pendingDiscard != nil },
                set: { if !$0 { pendingDiscard = nil } }),
            presenting: pendingDiscard
        ) { entry in
            Button(
                model.discardKind(entry) == .trashUntracked ? "Move to Trash" : "Discard Changes",
                role: .destructive
            ) {
                model.discard(entry)
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            switch model.discardKind(entry) {
            case .trashUntracked:
                Text("This file isn't tracked by git. You can get it back from the Trash.")
            case .revertEdits:
                Text("Unstaged edits to this file will be lost. Staged changes are kept. This can't be undone.")
            }
        }
    }

    private var discardTitle: String {
        guard let entry = pendingDiscard else { return "" }
        let name = ((entry.workingTree?.newFile.path ?? "") as NSString).lastPathComponent
        return model.discardKind(entry) == .trashUntracked
            ? "Move \u{201C}\(name)\u{201D} to the Trash?"
            : "Discard changes to \u{201C}\(name)\u{201D}?"
    }

    private var leftColumn: some View {
        VStack(spacing: 0) {
            // Changes panel (top) with its own scroll.
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    changesList
                        .padding(.vertical, 6)
                }
            }
            .frame(maxHeight: effectiveChangesHeight)

            // Horizontal drag bar between changes and history.
            Color.clear
                .frame(height: 10)
                .contentShape(Rectangle())
                .overlay {
                    Rectangle().fill(.quaternary).frame(height: 1)
                }
                .onHover { hovering in
                    if hovering {
                        NSCursor.resizeUpDown.set()
                    } else if NSCursor.current == NSCursor.resizeUpDown {
                        NSCursor.arrow.set()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .named("git-left"))
                        .onChanged { value in
                            changesHeight = min(
                                max(120, value.location.y),
                                640)
                        })

            // History panel fills the rest.
            ScrollView {
                historyList
                    .padding(.vertical, 6)
            }

            Divider()

            commitBox
        }
        .coordinateSpace(name: "git-left")
    }

    private var changesList: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("CHANGES")
            if model.staged.isEmpty && model.unstaged.isEmpty {
                Text("No changes")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            if !model.staged.isEmpty {
                subHeader("Staged")
                ForEach(model.staged, id: \.self) { change in
                    statusRow(change)
                }
            }
            if !model.unstaged.isEmpty {
                subHeader("Working Tree")
                ForEach(model.unstaged, id: \.self) { change in
                    statusRow(change)
                }
            }
        }
    }

    private var historyList: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("HISTORY")
            if model.commits.isEmpty {
                Text("No commits")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            ForEach(model.commits) { commit in
                commitRow(commit)
            }
        }
    }

    // MARK: Headers

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 3)
    }

    private func subHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 12)
            .padding(.vertical, 2)
    }

    // MARK: Rows

    private func statusRow(_ change: GitRepoModel.Change) -> some View {
        let entry = change.entry
        let delta = change.delta
        let path = delta?.newFile.path ?? delta?.oldFile.path ?? "?"
        let stats = model.lineStats[change] ?? (additions: 0, deletions: 0)
        let selected = model.selectedChange == change
        let marker = Self.marker(change)

        return HStack(spacing: 6) {
            Text(marker.symbol)
                .font(.system(size: 10, weight: .bold).monospaced())
                .foregroundStyle(marker.color)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 12))
                    .lineLimit(1)
                Text((path as NSString).deletingLastPathComponent)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text("+\(stats.additions)")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.green)
            Text("−\(stats.deletions)")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.red)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(selected ? Color.accentColor.opacity(0.15) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { model.select(change) }
        .contextMenu {
            if change.side == .staged {
                Button("Unstage") { model.unstage(entry) }
            } else {
                Button("Stage") { model.stage(entry) }
                Button("Discard Changes…") { pendingDiscard = entry }
            }
        }
    }

    private func commitRow(_ commit: GitGraphCommit) -> some View {
        let selected = model.selectedCommitID == commit.id
        return HStack(spacing: 6) {
            // Mini graph rail: this commit's dot plus rails to parents.
            HStack(spacing: 2) {
                ForEach(0..<max(1, commit.lane + 1), id: \.self) { lane in
                    Circle()
                        .fill(lane == commit.lane ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: lane == commit.lane ? 6 : 4, height: lane == commit.lane ? 6 : 4)
                }
            }
            .frame(width: 34, alignment: .leading)

            VStack(alignment: .leading, spacing: 1) {
                Text(commit.summary)
                    .font(.system(size: 12))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(commit.id.abbreviated)
                        .font(Font(PreviewFont.terminalSmall))
                        .foregroundStyle(.tertiary)
                    Text(commit.author)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(commit.date, format: .dateTime.month().day())
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(selected ? Color.accentColor.opacity(0.15) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { model.selectCommit(commit) }
    }

    // MARK: Commit box

    private var commitBox: some View {
        VStack(spacing: 8) {
            if let error = model.errorMessage {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            TextEditor(text: $model.commitMessage)
                .font(.system(size: 12))
                .frame(height: 56)
                .scrollContentBackground(.hidden)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(.quaternary))
                .overlay(alignment: .topLeading) {
                    if model.commitMessage.isEmpty {
                        Text("Commit message")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
            HStack {
                Button("Stage All") { model.stageAll() }
                    .controlSize(.small)
                Spacer()
                Button("Stash") { model.stashPush() }
                    .controlSize(.small)
                Button("Commit") {
                    Task { await model.commitStaged() }
                }
                .controlSize(.small)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.commitMessage.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
    }

    /// The row's status letter, from its own side only: a file added to
    /// the index and then edited is "A" under Staged and "M" under
    /// Working Tree.
    private static func marker(_ change: GitRepoModel.Change) -> (symbol: String, color: Color) {
        let status = change.entry.status
        if status.contains(.conflicted) { return ("!", .red) }
        switch change.side {
        case .staged:
            if status.contains(.indexNew) { return ("A", .green) }
            if status.contains(.indexModified) { return ("M", .orange) }
            if status.contains(.indexDeleted) { return ("D", .red) }
            if status.contains(.indexRenamed) { return ("R", .blue) }
            if status.contains(.indexTypeChange) { return ("T", .orange) }
        case .workingTree:
            if status.contains(.workingTreeNew) { return ("U", .secondary) }
            if status.contains(.workingTreeModified) { return ("M", .orange) }
            if status.contains(.workingTreeDeleted) { return ("D", .red) }
            if status.contains(.workingTreeRenamed) { return ("R", .blue) }
            if status.contains(.workingTreeTypeChange) { return ("T", .orange) }
        }
        return ("?", .secondary)
    }
}

/// Unified-diff renderer: file header, hunk headers, +/- lines with row
/// tinting, the terminal's font. Also used for commit diffs (graph
/// selections).
struct GitDiffView: View {
    let patch: Patch?
    var title: String?
    /// File extension of the diffed file, for syntax highlighting.
    var fileExtension: String?

    /// Syntax-highlighted lines (by flat line index across hunks), tagged
    /// with the content they were computed for. Results for any other
    /// content are ignored, so a diff never shows another diff's text.
    @State private var highlight: (signature: Int, lines: [Int: AttributedString])?

    /// Identity of what is on screen: the diff's actual lines, not its
    /// path (patches built from blobs carry no path, and the same path
    /// changes content when staged, unstaged or viewed in a commit).
    private var signature: Int {
        var hasher = Hasher()
        hasher.combine(title)
        hasher.combine(fileExtension)
        for hunk in patch?.hunks ?? [] {
            hasher.combine(hunk.header)
            for line in hunk.lines {
                hasher.combine(line.content)
                hasher.combine(Self.isDeletion(line))
            }
        }
        return hasher.finalize()
    }

    var body: some View {
        Group {
            if let patch {
                let signature = signature
                diffBody(
                    patch,
                    highlighted: highlight?.signature == signature ? highlight?.lines ?? [:] : [:])
                    .task(id: signature) {
                        let lines = await Self.highlightedLines(patch, fileExtension: fileExtension)
                        if !Task.isCancelled { highlight = (signature, lines) }
                    }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.left.arrow.right.square")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(title ?? "Select a file or commit to see its diff")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 12))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func diffBody(_ patch: Patch, highlighted: [Int: AttributedString]) -> some View {
        let font = PreviewFont.terminal
        // Flat index of each hunk's first line, matching highlightedLines.
        let starts = patch.hunks.reduce(into: [0]) { $0.append($0.last! + $1.lines.count) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let title {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04))
                }
                ForEach(Array(patch.hunks.enumerated()), id: \.offset) { hunkIndex, hunk in
                    hunkHeader(hunk)
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { lineIndex, line in
                        lineRow(line, font: font,
                                highlighted: highlighted[starts[hunkIndex] + lineIndex])
                    }
                }
            }
        }
    }

    private static func isDeletion(_ line: Patch.Hunk.Line) -> Bool {
        line.type == .deletion || line.type == .deletionEOF
    }

    /// Per-line syntax highlighting: each line highlighted on its own
    /// (simple and index-safe; multi-line constructs like block comments
    /// lose color on continuation lines — acceptable for a diff view).
    /// Two passes: additions+context as one document in hunk order,
    /// deletions as one document — then both maps merge keyed by the
    /// line's flat index across hunks.
    private static func highlightedLines(
        _ patch: Patch, fileExtension: String?
    ) async -> [Int: AttributedString] {
        guard let fileExtension,
              let language = SyntaxHighlighter.language(forExtension: fileExtension)
        else { return [:] }

        func body(_ line: Patch.Hunk.Line) -> String {
            line.content.hasSuffix("\n")
                ? String(line.content.dropLast()) : line.content
        }

        // Collect flat indices for both sides.
        var index = 0
        var newEntries: [(Int, String)] = []
        var oldEntries: [(Int, String)] = []
        for hunk in patch.hunks {
            for line in hunk.lines {
                if isDeletion(line) {
                    oldEntries.append((index, body(line)))
                } else {
                    newEntries.append((index, body(line)))
                }
                index += 1
            }
        }

        var indexed: [Int: AttributedString] = [:]
        // Highlight both sides as documents (keeps within-side context
        // for strings/comments better than per-line).
        if let whole = await SyntaxHighlighter.attributedString(
            for: newEntries.map(\.1).joined(separator: "\n"), language: language) {
            let lines = SyntaxHighlighter.splitLines(whole)
            for (position, index) in newEntries.map(\.0).enumerated()
            where position < lines.count {
                indexed[index] = AttributedString(lines[position])
            }
        }
        if let whole = await SyntaxHighlighter.attributedString(
            for: oldEntries.map(\.1).joined(separator: "\n"), language: language) {
            let lines = SyntaxHighlighter.splitLines(whole)
            for (position, index) in oldEntries.map(\.0).enumerated()
            where position < lines.count {
                indexed[index] = AttributedString(lines[position])
            }
        }
        return indexed
    }

    private func hunkHeader(_ hunk: Patch.Hunk) -> some View {
        Text(hunk.header.trimmingCharacters(in: .whitespacesAndNewlines))
            .font(Font(PreviewFont.terminalSmall))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04))
    }

    private func lineRow(
        _ line: Patch.Hunk.Line, font: NSFont, highlighted: AttributedString?
    ) -> some View {
        let marker: String
        let tint: Color
        switch line.type {
        case .addition, .additionEOF: marker = "+"; tint = .green.opacity(0.10)
        case .deletion, .deletionEOF: marker = "-"; tint = .red.opacity(0.10)
        default: marker = " "; tint = .clear
        }
        let content = line.content
        let body = content.hasSuffix("\n") ? String(content.dropLast()) : content
        return HStack(alignment: .top, spacing: 0) {
            Text(marker)
                .foregroundStyle(marker == "+" ? .green : marker == "-" ? .red : .secondary)
                .frame(width: 18, alignment: .center)
            if let highlighted {
                Text(highlighted)
                    .textSelection(.enabled)
            } else {
                Text(body)
                    .textSelection(.enabled)
            }
        }
        .font(Font(font))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint)
    }
}

extension GitDiffView: Equatable {
    static func == (lhs: GitDiffView, rhs: GitDiffView) -> Bool {
        lhs.patch == rhs.patch
            && lhs.title == rhs.title
            && lhs.fileExtension == rhs.fileExtension
    }
}
