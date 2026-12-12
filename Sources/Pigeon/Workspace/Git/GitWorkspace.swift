import AppKit
import SwiftGitX
import SwiftUI

/// Git sheet: a single left column (changes on top, history with the
/// mini graph below) and the diff on the right, with a draggable
/// split. All git operations go through SwiftGitX (libgit2) except
/// stashes, which shell out to the git CLI.
struct GitWorkspace: View {
    let repoURL: URL
    var preferredSize: CGSize = CGSize(width: 860, height: 560)

    @StateObject private var model = GitRepoModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GitChangesPane(model: model)
        }
        .frame(width: preferredSize.width, height: preferredSize.height)
        .task { await model.load(repoURL: repoURL) }
        .onReceive(NotificationCenter.default.publisher(for: .pigeonGitDidChange)) { _ in
            Task { await model.refresh() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(repoURL.lastPathComponent)
                .font(.system(size: 12, weight: .medium))
            if let branch = model.currentBranch {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(branch)
                    .font(.system(size: 12, weight: .medium))
            }

            Spacer()

            Button {
                Task { await model.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh")

            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }
}

/// Async repository state for the Git sheet. One refresh loads status,
/// stash list, branch, and (lazily available to the graph pane) log.
@MainActor
final class GitRepoModel: ObservableObject {
    @Published var status: [StatusEntry] = []
    @Published var stashes: [StashListItem] = []
    @Published var currentBranch: String?
    @Published var aheadBehind: (Int, Int)?
    @Published var commits: [GitGraphCommit] = []
    @Published var selectedChange: Change?
    @Published var selectedCommitID: OID?
    @Published var patch: Patch?
    @Published var selectedPath: String?
    @Published var commitMessage = ""
    @Published var errorMessage: String?
    /// +/- line counts per status entry, loaded lazily per selection
    /// batch (diffing every file on refresh would be slow on big
    /// changesets).
    @Published var lineStats: [Change: (additions: Int, deletions: Int)] = [:]

    /// One row of the changes list. A file with both staged and unstaged
    /// edits appears twice, once per side, like `git status`.
    struct Change: Hashable {
        enum Side: Hashable { case staged, workingTree }
        let entry: StatusEntry
        let side: Side

        var delta: Diff.Delta? {
            side == .staged ? entry.index : entry.workingTree
        }
    }

    private(set) var repository: Repository?
    private(set) var repoURL: URL?

    struct StashListItem: Identifiable, Equatable {
        let id: Int
        let message: String
    }

    func load(repoURL: URL) async {
        self.repoURL = repoURL
        await refresh()
    }

    func refresh() async {
        let url = repoURL
        guard let url else { return }
        let repo: Repository
        do {
            repo = try Repository.open(at: url)
        } catch {
            errorMessage = "Not a git repository: \(url.path)"
            return
        }
        repository = repo
        errorMessage = nil
        await reloadStatus()
        await reloadStashes()
        loadBranch()
        await loadLog()
        await loadLineStats()
    }

    /// +/− counts for each row (from that side's patch hunks).
    private func loadLineStats() async {
        guard let repo = repository else { return }
        var result: [Change: (additions: Int, deletions: Int)] = [:]
        for change in staged + unstaged {
            guard let patch = try? Self.patch(for: change, in: repo) else { continue }
            var additions = 0, deletions = 0
            for hunk in patch.hunks {
                for line in hunk.lines {
                    switch line.type {
                    case .addition, .additionEOF: additions += 1
                    case .deletion, .deletionEOF: deletions += 1
                    default: break
                    }
                }
            }
            result[change] = (additions, deletions)
        }
        lineStats = result
    }

    private func reloadStatus() async {
        guard let repo = repository else { return }
        do {
            status = try repo.status()
        } catch {
            errorMessage = "status failed: \(Self.describe(error))"
        }
    }

    private func loadBranch() {
        guard let repo = repository else { return }
        if repo.isHEADDetached {
            // SwiftGitX reports a detached HEAD as a branch named "HEAD".
            currentBranch = "detached HEAD"
        } else if let head = try? repo.HEAD as? Branch {
            currentBranch = head.name
        } else if repo.isHEADUnborn, let url = repoURL {
            // No commit yet, so no branch object; HEAD still names the
            // branch the first commit will create.
            let name = GitCLI.run(["symbolic-ref", "--short", "-q", "HEAD"], cwd: url)
            currentBranch = name.succeeded
                ? name.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        } else {
            currentBranch = nil
        }
    }

    private func reloadStashes() async {
        guard let url = repoURL else { return }
        // SwiftGitX doesn't wrap stash enumeration; ask the CLI (it's
        // the same repository and object database).
        // %gd is "stash@{N}"; anything else (a failed run, an odd
        // format) is skipped rather than guessed at.
        let result = GitCLI.run(["stash", "list", "--format=%gd|%s"], cwd: url)
        guard result.succeeded else {
            stashes = []
            return
        }
        stashes = result.output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].hasPrefix("stash@{"), parts[0].hasSuffix("}"),
                  let index = Int(parts[0].dropFirst(7).dropLast())
            else { return nil }
            return StashListItem(id: index, message: String(parts[1]))
        }
    }

    private func loadLog() async {
        guard let repo = repository else { return }
        // An unborn branch has no history; that isn't an error.
        if repo.isHEADUnborn {
            commits = []
            return
        }
        // Parents come with the commit objects; the graph layout is
        // computed from them in GitGraphCommit.make.
        var result: [GitGraphCommit] = []
        let sequence: CommitSequence
        do {
            sequence = try repo.log(sorting: .topological)
        } catch {
            errorMessage = "log failed: \(Self.describe(error))"
            return
        }
        for commit in sequence.prefix(300) {
            result.append(GitGraphCommit(commit: commit))
        }
        commits = GitGraphCommit.assignLanes(result)
    }

    // MARK: Selection / diff

    /// Rows with staged changes (HEAD → index).
    var staged: [Change] {
        status.filter { $0.index != nil }.map { Change(entry: $0, side: .staged) }
    }

    /// Rows with working-tree changes (index → working tree).
    var unstaged: [Change] {
        status.filter { $0.workingTree != nil }.map { Change(entry: $0, side: .workingTree) }
    }

    func select(_ change: Change?) {
        selectedChange = change
        selectedCommitID = nil
        patch = nil
        guard let change, let repo = repository, let delta = change.delta else { return }
        selectedPath = delta.newFile.path.isEmpty ? delta.oldFile.path : delta.newFile.path
        do {
            patch = try Self.patch(for: change, in: repo)
        } catch {
            errorMessage = "diff failed: \(Self.describe(error))"
        }
    }

    /// Select a commit from the history: show its diff (against its
    /// first parent) — first file's patch for now; the graph pane grows
    /// a file list next.
    func selectCommit(_ commit: GitGraphCommit) {
        selectedChange = nil
        selectedCommitID = commit.id
        patch = nil
        selectedPath = nil
        guard let repo = repository else { return }
        do {
            let full = try repo.show(id: commit.id) as Commit
            if let parents = try? full.parents, let parent = parents.first {
                let treeDiff = try repo.diff(from: parent, to: full)
                patch = treeDiff.patches.first
            }
        } catch {
            errorMessage = "commit diff failed: \(Self.describe(error))"
        }
    }

    /// The patch for one side of a status entry, built from the right
    /// pair of contents. (SwiftGitX's `patch(from: delta)` diffs a staged
    /// modification against the working-tree file, so staged rows showed
    /// unstaged edits too; it also fails on added files and returns
    /// nothing for deletions.)
    ///
    /// - staged: HEAD blob → index blob (either side absent for an
    ///   addition or deletion);
    /// - working tree: index blob → the file on disk (absent when it was
    ///   deleted; no old side when untracked).
    static func patch(for change: Change, in repo: Repository) throws -> Patch? {
        guard let delta = change.delta else { return nil }
        func blob(_ file: Diff.File) throws -> Blob? {
            file.id == .zero ? nil : try repo.show(id: file.id) as Blob
        }
        let old = delta.type == .added || delta.type == .untracked ? nil : try blob(delta.oldFile)
        switch change.side {
        case .staged:
            let new = delta.type == .deleted ? nil : try blob(delta.newFile)
            return try repo.patch(from: old, to: new)
        case .workingTree:
            if delta.type == .deleted {
                return try repo.patch(from: old, to: Blob?.none)
            }
            let file = try repo.workingDirectory.appendingPathComponent(delta.newFile.path)
            return try repo.patch(from: old, to: file)
        }
    }

    // MARK: Actions

    /// Runs a mutation, then refreshes. A failure is reported after the
    /// refresh (which clears stale errors), so it stays on screen.
    private func perform(_ what: String, _ body: (Repository) throws -> Void) {
        guard let repo = repository else { return }
        var failure: String?
        do {
            try body(repo)
        } catch {
            failure = "\(what) failed: \(Self.describe(error))"
        }
        Task {
            await refresh()
            select(nil)
            if let failure { errorMessage = failure }
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? SwiftGitXError { return error.message }
        return error.localizedDescription
    }

    /// Paths a delta touches (both sides of a rename).
    private static func paths(of delta: Diff.Delta) -> [String] {
        Array(Set([delta.oldFile.path, delta.newFile.path].filter { !$0.isEmpty })).sorted()
    }

    func stage(_ entry: StatusEntry) {
        guard let delta = entry.workingTree else { return }
        perform("stage") { try $0.add(paths: Self.paths(of: delta)) }
    }

    /// One index write and one refresh for the whole working tree.
    func stageAll() {
        let paths = unstaged.compactMap(\.delta).flatMap(Self.paths(of:))
        guard !paths.isEmpty else { return }
        perform("stage all") { try $0.add(paths: Array(Set(paths)).sorted()) }
    }

    func unstage(_ entry: StatusEntry) {
        guard let delta = entry.index else { return }
        let paths = Self.paths(of: delta)
        perform("unstage") { repo in
            // Unstage = reset the index entries to HEAD. On an unborn
            // branch there is no HEAD commit: unstaging means dropping
            // the entries from the index (the files stay on disk).
            if !repo.isHEADUnborn {
                guard let headCommit = try repo.HEAD.target as? Commit else {
                    throw GitCLI.Result.Failure(errorDescription: "HEAD isn't a commit")
                }
                try repo.reset(from: headCommit, paths: paths)
            } else {
                try GitCLI.run(
                    ["rm", "--cached", "--quiet", "--"] + paths, cwd: repo.workingDirectory)
                    .check()
            }
        }
    }

    /// What discarding a working-tree entry does, for the confirmation.
    enum DiscardKind {
        /// Untracked: the file goes to the Trash.
        case trashUntracked
        /// Tracked: working-tree edits are replaced with the staged (or
        /// committed) content. Staged changes are kept.
        case revertEdits
    }

    func discardKind(_ entry: StatusEntry) -> DiscardKind {
        entry.status.contains(.workingTreeNew) ? .trashUntracked : .revertEdits
    }

    func discard(_ entry: StatusEntry) {
        guard let delta = entry.workingTree else { return }
        switch discardKind(entry) {
        case .trashUntracked:
            perform("move to Trash") { repo in
                // Status paths are relative to the working tree, which is
                // asked of the repository rather than assumed.
                try FileManager.default.trashItem(
                    at: repo.workingDirectory.appendingPathComponent(delta.newFile.path),
                    resultingItemURL: nil)
            }
        case .revertEdits:
            // Working tree only, like `git restore <path>`: the row lives
            // in the Working Tree list, so its staged half isn't touched.
            perform("discard") { try $0.restore(.workingTree, paths: Self.paths(of: delta)) }
        }
    }

    func commitStaged() async {
        guard let repo = repository,
              !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        do {
            _ = try repo.commit(message: commitMessage)
            commitMessage = ""
            await refresh()
        } catch {
            errorMessage = "commit failed: \(Self.describe(error))"
        }
    }

    // MARK: Stash (CLI-backed)

    func stashPush() {
        stash("stash", ["push", "--include-untracked"])
    }

    func stashApply(_ item: StashListItem) {
        stash("stash apply", ["apply", "stash@{\(item.id)}"])
    }

    func stashPop(_ item: StashListItem) {
        stash("stash pop", ["pop", "stash@{\(item.id)}"])
    }

    func stashDrop(_ item: StashListItem) {
        stash("stash drop", ["drop", "stash@{\(item.id)}"])
    }

    private func stash(_ what: String, _ arguments: [String]) {
        guard let url = repoURL else { return }
        perform(what) { _ in try GitCLI.run(["stash"] + arguments, cwd: url).check() }
    }
}

/// Thin wrapper for shelling out to git, for what SwiftGitX doesn't wrap
/// (stashes, removing index entries on an unborn branch).
enum GitCLI {
    struct Result {
        let status: Int32
        let output: String
        let errorOutput: String

        var succeeded: Bool { status == 0 }

        struct Failure: LocalizedError {
            let errorDescription: String?
        }

        /// Throws git's own message when the command failed.
        func check() throws {
            guard !succeeded else { return }
            let message = errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(errorDescription: message.isEmpty ? "git exited with \(status)" : message)
        }
    }

    @discardableResult
    static func run(_ arguments: [String], cwd: URL) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_PAGER"] = "cat"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            return Result(status: -1, output: "", errorOutput: error.localizedDescription)
        }
        // Drain stderr concurrently: a full stderr pipe would block git
        // before it closes stdout.
        var errorData = Data()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            errorData = err.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        process.waitUntilExit()
        return Result(
            status: process.terminationStatus,
            output: String(decoding: data, as: UTF8.self),
            errorOutput: String(decoding: errorData, as: UTF8.self))
    }
}

extension Notification.Name {
    /// Posted after Git mutations so the sheet can refresh (also lets
    /// future callers outside the sheet trigger one).
    static let pigeonGitDidChange = Notification.Name("pigeonGitDidChange")
}
