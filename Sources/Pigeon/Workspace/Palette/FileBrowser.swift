import AppKit
import MarkdownUI
import SwiftUI
import UniformTypeIdentifiers

/// The terminal's configured font (font-family chain + font-size from
/// the kernel config file), used for code previews so the browser
/// reads like the terminal.
///
/// The config file is the source of truth: font-family is a repeatable
/// key whose LAST occurrence wins (same as the kernel), and the GUI's
/// UserDefaults copy is only set when the user picks from the Settings
/// picker — hand-edited configs leave it empty.
@MainActor
enum PreviewFont {
    /// Font matching the terminal's fallback chain: primary face +
    /// cascading fallbacks, so CJK glyphs land on the configured
    /// fallback face (e.g. Fira Code + Maple Mono CN) exactly like the
    /// kernel renders them, instead of degrading to the system CJK
    /// font. NSFont can't express chains; cascaded font descriptors can.
    private static func chainedFont(families: [String], size: CGFloat) -> NSFont? {
        let loaded = families.compactMap { NSFont(name: $0, size: size) }
        guard let primary = loaded.first else { return nil }
        guard loaded.count > 1 else { return primary }
        let cascade = loaded.dropFirst()
            .map { $0.fontDescriptor }
        let descriptor = primary.fontDescriptor.addingAttributes(
            [.cascadeList: cascade])
        return NSFont(descriptor: descriptor, size: size)
    }

    /// Chained font at an explicit size (the theme asks for its own
    /// point size; honor it rather than the terminal's).
    static func terminalSized(_ size: CGFloat) -> NSFont {
        font(size: size)
    }

    static var terminal: NSFont {
        font(size: spec.size)
    }

    /// Scaled variant for dense UI spots (path captions etc.).
    static var terminalSmall: NSFont {
        font(size: max(10, spec.size - 2))
    }

    /// Fonts are asked for once per rendered row; build each size once
    /// per config load (the kernel only sees config edits on reload too).
    private static var fonts: [CGFloat: NSFont] = [:]
    private static var cache: (generation: Int, spec: Spec)?

    private struct Spec {
        var families: [String]
        var size: CGFloat
    }

    private static var spec: Spec {
        let generation = Ghostty.App.shared.configGeneration
        if let cache, cache.generation == generation { return cache.spec }
        let spec = readSpec()
        cache = (generation, spec)
        fonts.removeAll()
        return spec
    }

    private static func font(size: CGFloat) -> NSFont {
        let families = spec.families  // refreshes the cache first
        if let font = fonts[size] { return font }
        let font = chainedFont(families: families, size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        fonts[size] = font
        return font
    }

    /// Parse font-family (repeatable, last wins — matching the kernel's
    /// semantics) and font-size from the config file. Parsed by hand:
    /// font-family is a repeatable key config_get can't return.
    private static func readSpec() -> Spec {
        var families: [String] = []
        var size: CGFloat = KernelSettings.shared.fontSize
        let url = Ghostty.ConfigStore.configFileURL
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for rawLine in text.components(separatedBy: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#") || !line.contains("=") { continue }
                let parts = line.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = parts[0].trimmingCharacters(in: .whitespaces)
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                switch key {
                case "font-family":
                    // Empty value resets the list (kernel semantics).
                    if value.isEmpty { families.removeAll() }
                    else { families.append(value) }
                case "font-size":
                    if let parsed = Double(value), parsed > 0 { size = parsed }
                default: break
                }
            }
        }
        return Spec(families: families, size: size)
    }
}

/// File browser opened from the command palette's "Browse Files"
/// action: a lazily-expanded directory tree on the left (starting with
/// the *contents* of the terminal's working directory — no parent row),
/// a preview pane on the right. Code files get highlight.js syntax
/// colors (Highlightr), markdown renders as styled text, images show
/// inline; everything is line-lazy so big files stay smooth.
struct FileBrowser: View {
    @Environment(\.dismiss) private var dismiss

    /// Root of the tree: the working directory of the tab that opened
    /// the palette.
    let rootURL: URL
    /// Sheet size, derived from the presenting window (proportional,
    /// slightly smaller, centered).
    var preferredSize: CGSize = CGSize(width: 720, height: 520)
    let initialSelectionURL: URL?
    /// Left pane width; live-adjusted by the divider drag. Defaults to
    /// roughly a third of the sheet — narrow tree, wide preview.
    @State private var treeWidth: CGFloat?
    /// Search field state: when non-nil, the tree shows matching files
    /// anywhere under the root (recursive) instead of the directory tree.
    @State private var searchQuery: String?
    /// Search hits for the current query (computed off-main; set when
    /// done). Reset whenever the query changes.
    @State private var searchMatches: [FileNode]?
    /// Autofocus the search field when the browser opens.
    @FocusState private var focusSearch: Bool

    private var effectiveTreeWidth: CGFloat {
        treeWidth ?? min(260, preferredSize.width * 0.32)
    }

    @StateObject private var selection: FileSelection

    init(
        rootURL: URL,
        preferredSize: CGSize = CGSize(width: 720, height: 520),
        initialSelectionURL: URL? = nil
    ) {
        self.rootURL = rootURL
        self.preferredSize = preferredSize
        self.initialSelectionURL = initialSelectionURL
        _selection = StateObject(
            wrappedValue: FileSelection(url: initialSelectionURL))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text(rootURL.path)
                    .font(Font(PreviewFont.terminalSmall))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)

            Divider()

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField("Search files…", text: searchBinding)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .onSubmit { focusSearch = false }
                            .focused($focusSearch)
                        if searchQuery != nil {
                            Button {
                                searchQuery = nil
                                searchMatches = nil
                                focusSearch = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    Divider()
                    ScrollView {
                        if let results = searchMatches, searchQuery != nil {
                            SearchResultList(results: results, selection: selection)
                                .padding(.vertical, 6)
                        } else {
                            FileTreeLevel(directory: rootURL, depth: 0, selection: selection)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6)
                        }
                    }
                }
                .frame(width: effectiveTreeWidth)

                // Draggable divider: narrow tree on the left, wide
                // preview on the right. The drag sets the width from the
                // pointer's position in the split's coordinate space —
                // no delta bookkeeping, and the drag survives the
                // divider sliding under the pointer.
                Color.clear
                    .frame(width: 10)
                    .contentShape(Rectangle())
                    .overlay {
                        Rectangle()
                            .fill(.quaternary)
                            .frame(width: 1)
                    }
                    .onHover { hovering in
                        // set() (not push/pop): the divider moves under
                        // the pointer during drags, which would unbalance
                        // the cursor stack.
                        if hovering {
                            NSCursor.resizeLeftRight.set()
                        } else if NSCursor.current == NSCursor.resizeLeftRight {
                            NSCursor.arrow.set()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named("pigeon-split"))
                            .onChanged { value in
                                treeWidth = min(
                                    max(160, value.location.x),
                                    preferredSize.width - 260)
                            }
                    )

                Group {
                    if let url = selection.url {
                        FilePreview(url: url)
                            .equatable()
                    } else {
                        EmptyHint(icon: "doc.text.magnifyingglass",
                                  title: "No file selected",
                                  subtitle: "Pick a file from the tree to preview it")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .coordinateSpace(name: "pigeon-split")
        }
        .frame(width: preferredSize.width, height: preferredSize.height)
        .onAppear { focusSearch = true }
    }

    private var searchBinding: Binding<String> {
        Binding(
            get: { searchQuery ?? "" },
            set: { newValue in
                searchQuery = newValue.isEmpty ? nil : newValue
                searchMatches = nil
                scheduleSearch()
            })
    }

    /// Debounced search-as-you-type: fd runs off-main, respects
    /// .gitignore, and parallelizes the walk natively — broad queries
    /// over big trees return without beachballing. fd missing falls
    /// back to no results rather than a hand-rolled walk: fast broad
    /// search is the whole point.
    private func scheduleSearch() {
        searchTask?.cancel()
        guard let query = searchQuery?.trimmingCharacters(in: .whitespaces),
              !query.isEmpty
        else { return }
        let root = rootURL
        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let matches = await Task.detached(priority: .userInitiated) {
                Self.fdSearch(query, root: root)
            }.value
            guard !Task.isCancelled else { return }
            searchMatches = matches
        }
    }

    @State private var searchTask: Task<Void, Never>?

    /// fd binary, if installed.
    nonisolated private static var fdPath: String? {
        ["/opt/homebrew/bin/fd", "/usr/local/bin/fd"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Name-substring search via fd: dotfiles included, .gitignore
    /// respected (fd's default), files and directories, capped. The
    /// query is a literal substring (`a.b`, `(1)`, `[x]` mean what they
    /// say) and goes after `--`, so one starting with `-` isn't an option.
    nonisolated private static func fdSearch(_ query: String, root: URL) -> [FileNode] {
        guard let fd = fdPath else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: fd)
        process.arguments = [
            "--fixed-strings",
            "--hidden",
            "--max-results", "500",
            "--max-depth", "12",
            "--absolute-path",
            "--type", "f", "--type", "d",
            "--", query, root.path,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        return String(data: data, encoding: .utf8)?
            .components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .map { line -> FileNode in
                let url = URL(fileURLWithPath: line)
                var isDir: ObjCBool = false
                let isDirectory = FileManager.default.fileExists(
                    atPath: line, isDirectory: &isDir) && isDir.boolValue
                return FileNode(url: url, isDirectory: isDirectory)
            } ?? []
    }
}

/// Currently previewed URL, shared by the tree rows and the pane.
@MainActor
final class FileSelection: ObservableObject {
    @Published var url: URL?

    init(url: URL? = nil) {
        self.url = url
    }

    func select(_ url: URL) {
        self.url = url
    }
}

/// One tree entry. Immutable value; expansion state lives in the views,
/// which is what makes clicks actually re-render (OutlineGroup over a
/// plain class silently ignores mutations — that was the bug).
struct FileNode: Identifiable {
    let url: URL
    let isDirectory: Bool

    var id: String { url.path }
    var displayName: String { url.lastPathComponent }

    /// Entries of a directory: directories first, then files, both
    /// name-sorted. Empty array for an empty directory. Blocking file
    /// system work: call it off the main thread.
    static func loadChildren(of url: URL) -> [FileNode] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles])
        else { return [] }
        var dirs: [FileNode] = []
        var files: [FileNode] = []
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            var isDirectory = values?.isDirectory ?? false
            if values?.isSymbolicLink == true {
                // A link to a directory browses like one: follow it.
                var isDir: ObjCBool = false
                isDirectory = FileManager.default.fileExists(atPath: entry.path, isDirectory: &isDir)
                    && isDir.boolValue
            }
            if isDirectory {
                dirs.append(FileNode(url: entry, isDirectory: true))
            } else {
                files.append(FileNode(url: entry, isDirectory: false))
            }
        }
        let byName: (FileNode, FileNode) -> Bool = {
            $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent)
                == .orderedAscending
        }
        return dirs.sorted(by: byName) + files.sorted(by: byName)
    }
}

/// One directory's entries as tree rows. Children load once, off the
/// main thread, when the level first appears (it only enters the
/// hierarchy once its parent expands).
private struct FileTreeLevel: View {
    let directory: URL
    let depth: Int
    @ObservedObject var selection: FileSelection

    @State private var entries: [FileNode]?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if let entries {
                if entries.isEmpty {
                    Text("(empty)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, indent(depth))
                        .padding(.vertical, 2)
                }
                ForEach(entries) { node in
                    FileTreeRow(node: node, depth: depth, selection: selection)
                }
            }
        }
        .task {
            guard entries == nil else { return }
            let directory = directory
            let loaded = await Task.detached(priority: .userInitiated) {
                FileNode.loadChildren(of: directory)
            }.value
            entries = loaded
        }
    }
}

/// One row plus — for a directory — its nested level while expanded.
private struct FileTreeRow: View {
    let node: FileNode
    let depth: Int
    @ObservedObject var selection: FileSelection

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            if isExpanded {
                FileTreeLevel(directory: node.url, depth: depth + 1, selection: selection)
            }
        }
    }

    private var row: some View {
        HStack(spacing: 6) {
            if node.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            } else {
                Color.clear.frame(width: 9)
            }
            Image(systemName: node.isDirectory ? "folder.fill" : "doc")
                .font(.system(size: 11))
                .foregroundStyle(node.isDirectory ? Color.accentColor : .secondary)
            Text(node.displayName)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.leading, indent(depth))
        .padding(.vertical, 2.5)
        .padding(.trailing, 8)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(selection.url == node.url
                      ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if node.isDirectory {
                isExpanded.toggle()
            } else {
                selection.select(node.url)
            }
        }
        .contextMenu { FileContextMenu(url: node.url).content }
    }
}

private func indent(_ depth: Int) -> CGFloat {
    CGFloat(depth) * 14 + 6
}

/// Flat list of search hits: relative-path subtitles, click selects.
private struct SearchResultList: View {
    let results: [FileNode]
    @ObservedObject var selection: FileSelection

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(results) { node in
                HStack(spacing: 6) {
                    Image(systemName: node.isDirectory ? "folder.fill" : "doc")
                        .font(.system(size: 11))
                        .foregroundStyle(node.isDirectory ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(node.displayName)
                            .font(.system(size: 12))
                            .lineLimit(1)
                        Text(node.url.path)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(selection.url == node.url
                              ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .contentShape(Rectangle())
                .onTapGesture { selection.select(node.url) }
                .contextMenu { FileContextMenu(url: node.url).content }
            }
        }
    }
}

/// Open-with targets for the context menu.
@MainActor
enum FileOpenActions {
    /// VS Code, found by bundle id wherever it is installed (the `code`
    /// CLI is optional and its location varies).
    static var vsCode: URL? { VSCode.appURL }

    static func openWithDefaultApp(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// Ask which application, then open with it.
    static func openWithChosenApp(_ url: URL) {
        guard let app = OpenWith.chooseApplication(toOpen: url) else { return }
        OpenWith.open(url, with: app)
    }

    /// Reveal in Finder — the natural third leg of an open-with menu.
    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// Context menu pieces shared by tree rows and search results.
@MainActor
struct FileContextMenu {
    let url: URL

    @ViewBuilder var content: some View {
        Button("Open") { FileOpenActions.openWithDefaultApp(url) }
        if let vsCode = FileOpenActions.vsCode {
            Button("Open in VS Code") { OpenWith.open(url, with: vsCode) }
        }
        Button("Open With…") { FileOpenActions.openWithChosenApp(url) }
        Button("Reveal in Finder") { FileOpenActions.revealInFinder(url) }
    }
}

/// macOS-13-compatible placeholder (ContentUnavailableView is 14+).
private struct EmptyHint: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Right-hand pane: renders whatever is selected. Loading (decode +
/// highlight) happens on a background task; rows render lazily so a
/// 256 KB file never beachballs the browser.
private struct FilePreview: View, Equatable {
    static func == (lhs: FilePreview, rhs: FilePreview) -> Bool {
        lhs.url == rhs.url
    }
    let url: URL

    @State private var preview: PreviewBody?
    @StateObject private var markdownHighlights = MarkdownHighlightStore()

    enum PreviewBody {
        case plain([NSAttributedString])
        case code([NSAttributedString], truncated: Bool)
        case markdown(String)
        case image(NSImage)
        case binary(Int64)
        case directory(Int?)
        /// FIFO, socket, device: opening or reading one can block forever.
        case special
    }

    private struct LoadedImage: @unchecked Sendable {
        let value: NSImage
    }

    var body: some View {
        Group {
            switch preview {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .plain(let lines):
                lineList(lines, truncated: false)
            case .code(let lines, let truncated):
                lineList(lines, truncated: truncated)
            case .markdown(let source):
                ScrollView {
                    Markdown(source)
                        .markdownTheme(Self.terminalCodeTheme)
                        .markdownCodeSyntaxHighlighter(
                            MarkdownCodeHighlighter(store: markdownHighlights))
                        .textSelection(.enabled)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .image(let image):
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image).interpolation(.high).padding(12)
                }
            case .binary(let size):
                EmptyHint(icon: "doc.badge.ellipsis", title: "Binary file",
                          subtitle: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            case .special:
                EmptyHint(icon: "questionmark.folder", title: "Special file",
                          subtitle: "Pipes, sockets and devices aren't previewed")
            case .directory(let count):
                EmptyHint(icon: "folder", title: "Folder",
                          subtitle: count.map { $0 == 1 ? "1 item" : "\($0) items" } ?? "Can't be listed")
            }
        }
        .overlay(alignment: .bottom) {
            Text(url.lastPathComponent)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .onChange(of: url) { _ in preview = nil }
        .task(id: url) { await load() }
    }

    /// GitHub theme with the terminal's font family/size for inline and
    /// fenced code — preview text should read like the terminal.
    @MainActor
    static var terminalCodeTheme: Theme {
        let font = PreviewFont.terminal
        return .gitHub
            .code {
                if let family = font.familyName {
                    FontFamily(.custom(family))
                }
                FontSize(CGFloat(font.pointSize))
            }
    }

    private func lineList(_ lines: [NSAttributedString], truncated: Bool) -> some View {
        let font = PreviewFont.terminal
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(AttributedString(line))
                        .font(Font(font))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 0.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if truncated {
                    Text("… truncated — file continues")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(12)
                }
            }
            .padding(.vertical, 8)
            .textSelection(.enabled)
        }
    }

    /// Runs under `.task(id: url)`, which cancels it when the selection
    /// moves on. The detached work below doesn't inherit that, so every
    /// result is checked before it is shown: a slow file must never
    /// replace the preview of the one selected after it.
    private func load() async {
        let url = self.url
        func show(_ body: PreviewBody) {
            guard !Task.isCancelled else { return }
            preview = body
        }
        let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .contentTypeKey, .isDirectoryKey, .isRegularFileKey])
        if values?.isDirectory == true {
            // Search results list folders too.
            let count = await Task.detached(priority: .userInitiated) {
                (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.count
            }.value
            show(.directory(count))
            return
        }
        guard values?.isRegularFile == true else {
            show(.special)
            return
        }
        let size = values?.fileSize ?? 0
        let isImage = values?.contentType?.conforms(to: .image) == true
            || ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "svg", "ico"]
                .contains(url.pathExtension.lowercased())

        if isImage {
            let image = await Task.detached(priority: .userInitiated) {
                NSImage(contentsOf: url).map(LoadedImage.init)
            }.value
            guard !Task.isCancelled else { return }
            if let image {
                show(.image(image.value))
                return
            }
        }

        // Read only what the preview can display, and do the file I/O off
        // main. The previous Data(contentsOf:) loaded an arbitrarily large
        // file on the UI actor before truncating it to 256 KB.
        let limit = 256 * 1024
        let loaded: Data? = await Task.detached(priority: .userInitiated, operation: {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            return try? handle.read(upToCount: limit + 1)
        }).value
        guard !Task.isCancelled else { return }
        guard let data = loaded else {
            show(.plain([NSAttributedString(string: "(unreadable)")]))
            return
        }
        if data.prefix(8192).contains(0) {
            show(.binary(Int64(max(size, data.count))))
            return
        }

        // Everything below is CPU work on strings — keep it off main.
        let rendered: PreviewBody = await Task.detached(priority: .userInitiated) {
            var slice = data.prefix(limit)
            // A truncated UTF-8 scalar is at most four bytes. Trim only
            // that partial tail; invalid bytes inside the file are decoded
            // lossily instead of discarding the entire preview.
            var attempts = 0
            while !slice.isEmpty, String(data: slice, encoding: .utf8) == nil,
                  data.count > limit, attempts < 4 {
                slice = slice.dropLast(1)
                attempts += 1
            }
            let text = String(data: slice, encoding: .utf8)
                ?? String(decoding: slice, as: UTF8.self)
            let truncated = data.count > limit || size > slice.count

            let isMarkdown = ["md", "markdown"].contains(url.pathExtension.lowercased())
            if isMarkdown {
                return PreviewBody.markdown(text)
            }
            if let lines = await SyntaxHighlighter.attributedLines(
                for: text, fileURL: url)
            {
                return .code(lines, truncated: truncated)
            }
            return .plain(text.components(separatedBy: "\n").map(NSAttributedString.init))
        }.value
        show(rendered)
    }
}
