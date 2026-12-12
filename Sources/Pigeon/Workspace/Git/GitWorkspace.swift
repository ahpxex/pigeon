import AppKit
import SwiftGitX
import SwiftUI

/// Git sheet: a single left column (changes on top, history with the
/// mini graph below) and the diff on the right, with a draggable
/// split. All git operations go through SwiftGitX (libgit2) except
/// stashing, which shells out to the git CLI; both run in GitWorker.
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

/// Repository state for the Git sheet. Reads and changes run in a
/// GitWorker (off the main thread, one at a time); this side only keeps
/// the latest results for the views.
@MainActor
final class GitRepoModel: ObservableObject {
    @Published var status: [StatusEntry] = []
    @Published var currentBranch: String?
    @Published var commits: [GitGraphCommit] = []
    @Published var selectedChange: Change?
    @Published var selectedCommitID: OID?
    @Published var patch: Patch?
    @Published var selectedPath: String?
    @Published var commitMessage = ""
    @Published var errorMessage: String?
    /// +/- line counts per row, computed with each refresh.
    @Published var lineStats: [Change: (additions: Int, deletions: Int)] = [:]

    typealias Change = GitChange

    private var worker: GitWorker?
    private(set) var repoURL: URL?
    /// Completed refreshes, so a test can wait for the one an action
    /// triggered (driver /git/state).
    private(set) var refreshCount = 0

    /// The most recently opened Git sheet's model, while it is open —
    /// for the driver (/git/*), which can't reach into a sheet.
    private(set) static weak var latest: GitRepoModel?

    /// Results of a refresh or a diff that a newer one has replaced are
    /// dropped rather than shown over it.
    private var refreshGeneration = 0
    private var selectionGeneration = 0

    func load(repoURL: URL) async {
        self.repoURL = repoURL
        Self.latest = self
        worker = GitWorker(url: repoURL)
        await refresh()
    }

    func refresh() async {
        guard let worker else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        let result: GitSnapshot
        do {
            result = try await worker.snapshot()
        } catch {
            guard generation == refreshGeneration else { return }
            errorMessage = GitWorker.describe(error)
            refreshCount += 1
            return
        }
        guard generation == refreshGeneration else { return }
        status = result.status
        currentBranch = result.branch
        commits = result.commits
        lineStats = result.lineStats
        errorMessage = result.error
        refreshCount += 1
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
        selectionGeneration += 1
        guard let change, let worker, let delta = change.delta else { return }
        selectedPath = delta.newFile.path.isEmpty ? delta.oldFile.path : delta.newFile.path
        showPatch("diff failed") { try await worker.patch(for: change) }
    }

    /// Select a commit from the history: show its diff (against its
    /// first parent) — first file's patch for now; the graph pane grows
    /// a file list next.
    func selectCommit(_ commit: GitGraphCommit) {
        selectedChange = nil
        selectedCommitID = commit.id
        patch = nil
        selectedPath = nil
        selectionGeneration += 1
        guard let worker else { return }
        let id = commit.id
        showPatch("commit diff failed") { try await worker.patch(forCommit: id) }
    }

    /// Load a patch for the current selection; dropped if the selection
    /// changed meanwhile.
    private func showPatch(_ what: String, _ load: @escaping () async throws -> Patch?) {
        let generation = selectionGeneration
        Task {
            do {
                let loaded = try await load()
                guard generation == selectionGeneration else { return }
                patch = loaded
            } catch {
                guard generation == selectionGeneration else { return }
                errorMessage = "\(what): \(GitWorker.describe(error))"
            }
        }
    }

    // MARK: Actions

    /// Runs a mutation, then refreshes. A failure is reported after the
    /// refresh (which clears stale errors), so it stays on screen.
    private func perform(_ what: String, _ body: @escaping (Repository) throws -> Void) {
        guard let worker else { return }
        Task {
            var failure: String?
            do {
                try await worker.perform(body)
            } catch {
                failure = "\(what) failed: \(GitWorker.describe(error))"
            }
            await refresh()
            select(nil)
            if let failure { errorMessage = failure }
        }
    }

    /// Paths a delta touches (both sides of a rename).
    private static func paths(of delta: Diff.Delta) -> [String] {
        Array(Set([delta.oldFile.path, delta.newFile.path].filter { !$0.isEmpty })).sorted()
    }

    func stage(_ entry: StatusEntry) {
        guard let delta = entry.workingTree else { return }
        let paths = Self.paths(of: delta)
        perform("stage") { try $0.add(paths: paths) }
    }

    /// One index write and one refresh for the whole working tree.
    func stageAll() {
        let paths = Array(Set(unstaged.compactMap(\.delta).flatMap(Self.paths(of:)))).sorted()
        guard !paths.isEmpty else { return }
        perform("stage all") { try $0.add(paths: paths) }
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
            let path = delta.newFile.path
            perform("move to Trash") { repo in
                // Status paths are relative to the working tree, which is
                // asked of the repository rather than assumed.
                try FileManager.default.trashItem(
                    at: repo.workingDirectory.appendingPathComponent(path),
                    resultingItemURL: nil)
            }
        case .revertEdits:
            // Working tree only, like `git restore <path>`: the row lives
            // in the Working Tree list, so its staged half isn't touched.
            let paths = Self.paths(of: delta)
            perform("discard") { try $0.restore(.workingTree, paths: paths) }
        }
    }

    func commitStaged() async {
        let message = commitMessage
        guard let worker, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        do {
            try await worker.commit(message: message)
            commitMessage = ""
            await refresh()
        } catch {
            errorMessage = "commit failed: \(GitWorker.describe(error))"
        }
    }

    /// Stash everything, untracked files included (git CLI: SwiftGitX
    /// doesn't wrap stashes; same repository and object database).
    func stashPush() {
        perform("stash") { repo in
            try GitCLI.run(["stash", "push", "--include-untracked"], cwd: repo.workingDirectory)
                .check()
        }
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
