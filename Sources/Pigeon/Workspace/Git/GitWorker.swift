import Foundation
import SwiftGitX

/// One row of the Git sheet's changes list. A file with both staged and
/// unstaged edits appears twice, once per side, like `git status`.
struct GitChange: Hashable {
    enum Side: Hashable { case staged, workingTree }
    let entry: StatusEntry
    let side: Side

    var delta: Diff.Delta? {
        side == .staged ? entry.index : entry.workingTree
    }
}

/// Everything the sheet shows about a repository, read in one pass.
struct GitSnapshot {
    var status: [StatusEntry] = []
    var branch: String?
    var commits: [GitGraphCommit] = []
    /// +/− line counts per changes-list row.
    var lineStats: [GitChange: (additions: Int, deletions: Int)] = [:]
    /// The first thing that failed while reading (the rest still loads).
    var error: String?
}

/// All libgit2 (and git CLI) work for one Git sheet. An actor so the
/// work runs off the main thread — status, log and diffs of a large
/// repository take long enough to freeze the UI — and one call at a
/// time: a libgit2 repository must not be used from two threads at once.
actor GitWorker {
    let url: URL

    /// Reopened on every snapshot so changes made outside Pigeon (the
    /// terminal, an editor) are picked up.
    private var repository: Repository?

    init(url: URL) {
        self.url = url
    }

    enum Failure: LocalizedError {
        case notARepository(URL)
        case noRepository

        var errorDescription: String? {
            switch self {
            case .notARepository(let url): return "Not a git repository: \(url.path)"
            case .noRepository: return "The repository isn't open"
            }
        }
    }

    // MARK: Reading

    func snapshot() throws -> GitSnapshot {
        let repo: Repository
        do {
            repo = try Repository.open(at: url)
        } catch {
            repository = nil
            throw Failure.notARepository(url)
        }
        repository = repo

        var snapshot = GitSnapshot()
        do {
            snapshot.status = try repo.status()
        } catch {
            snapshot.error = "status failed: \(Self.describe(error))"
        }
        snapshot.branch = branch(of: repo)
        do {
            snapshot.commits = try log(of: repo)
        } catch {
            snapshot.error = snapshot.error ?? "log failed: \(Self.describe(error))"
        }
        snapshot.lineStats = lineStats(for: snapshot.status, in: repo)
        return snapshot
    }

    private func branch(of repo: Repository) -> String? {
        if repo.isHEADDetached {
            // SwiftGitX reports a detached HEAD as a branch named "HEAD".
            return "detached HEAD"
        }
        if let head = try? repo.HEAD as? Branch {
            return head.name
        }
        if repo.isHEADUnborn {
            // No commit yet, so no branch object; HEAD still names the
            // branch the first commit will create.
            let name = GitCLI.run(["symbolic-ref", "--short", "-q", "HEAD"], cwd: url)
            return name.succeeded ? name.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
        return nil
    }

    /// The newest 300 commits with graph lanes. An unborn branch has no
    /// history, which isn't an error.
    private func log(of repo: Repository) throws -> [GitGraphCommit] {
        if repo.isHEADUnborn { return [] }
        let sequence = try repo.log(sorting: .topological)
        return GitGraphCommit.assignLanes(sequence.prefix(300).map(GitGraphCommit.init(commit:)))
    }

    /// +/− counts for each row, from that side's patch hunks.
    private func lineStats(
        for status: [StatusEntry], in repo: Repository
    ) -> [GitChange: (additions: Int, deletions: Int)] {
        let changes = status.filter { $0.index != nil }.map { GitChange(entry: $0, side: .staged) }
            + status.filter { $0.workingTree != nil }.map { GitChange(entry: $0, side: .workingTree) }
        var result: [GitChange: (additions: Int, deletions: Int)] = [:]
        for change in changes {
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
        return result
    }

    func patch(for change: GitChange) throws -> Patch? {
        try Self.patch(for: change, in: try openRepository())
    }

    /// A commit's diff against its first parent — the first file's
    /// patch for now. A root commit has no parent: its first file shows
    /// as added in full (libgit2's commit diff would compare the commit
    /// with itself and come back empty).
    func patch(forCommit id: OID) throws -> Patch? {
        let repo = try openRepository()
        let commit = try repo.show(id: id) as Commit
        if let parent = try commit.parents.first {
            return try repo.diff(from: parent, to: commit).patches.first
        }
        guard let blob = try firstBlob(in: try commit.tree, repo: repo) else { return nil }
        return try repo.patch(from: Blob?.none, to: blob)
    }

    /// The first file in a tree, depth first in tree order.
    private func firstBlob(in tree: Tree, repo: Repository) throws -> Blob? {
        for entry in tree.entries {
            switch entry.type {
            case .blob:
                return try repo.show(id: entry.id) as Blob
            case .tree:
                if let blob = try firstBlob(in: try repo.show(id: entry.id) as Tree, repo: repo) {
                    return blob
                }
            default:
                continue
            }
        }
        return nil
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
    private static func patch(for change: GitChange, in repo: Repository) throws -> Patch? {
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

    // MARK: Changing

    /// Run one mutation against the repository.
    func perform(_ body: (Repository) throws -> Void) throws {
        try body(try openRepository())
    }

    func commit(message: String) throws {
        _ = try openRepository().commit(message: message)
    }

    private func openRepository() throws -> Repository {
        guard let repository else { throw Failure.noRepository }
        return repository
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? SwiftGitXError { return error.message }
        return error.localizedDescription
    }
}
