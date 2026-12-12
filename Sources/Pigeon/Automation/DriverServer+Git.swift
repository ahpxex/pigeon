import Foundation
import SwiftGitX

/// Driver routes for the Git sheet (⇧⌘G, or ⌘G from the terminal). The sheet's rows and buttons
/// can't be clicked through the driver, so these act on its model
/// through the same methods the buttons call.
///
///   POST /git/open        -> open the sheet for the selected tab (as the shortcut does)
///   POST /git/close       -> close it
///   GET  /git/state       -> {open, repo, branch, staged, unstaged
///                             ([{path, additions, deletions}]), commits
///                             (summaries, newest first), selectedPath,
///                             patchHunks, error, refreshes}
///   POST /git/select      <- {path, side: staged|workingTree}
///   POST /git/selectCommit <- {index}  (into commits)
///   POST /git/stage | /git/unstage | /git/discard <- {path}
///   POST /git/refresh | /git/stageAll
///   POST /git/commit      <- {message}
///
/// Actions return at once; the work runs in the background. Poll
/// /git/state until `refreshes` grows to see the result.
extension DriverServer {
    @MainActor
    func handleGitRoute(_ request: LocalHTTP.Request, manager: TabManager) -> LocalHTTP.Response? {
        guard request.path.hasPrefix("/git/") else { return nil }

        if request.method == "POST", request.path == "/git/close" {
            NotificationCenter.default.post(name: .pigeonCloseGit, object: nil)
            return LocalHTTP.Response(json: ["ok": true])
        }
        if request.method == "POST", request.path == "/git/open" {
            NotificationCenter.default.post(
                name: .pigeonOpenGit, object: manager.selectedTab?.surfaceView)
            return LocalHTTP.Response(json: ["ok": true])
        }

        let model = GitRepoModel.latest
        if request.method == "GET", request.path == "/git/state" {
            guard let model else { return LocalHTTP.Response(json: ["open": false]) }
            return LocalHTTP.Response(json: gitStateJSON(model))
        }
        guard let model else { return LocalHTTP.Response(status: 409, error: "no Git sheet open") }
        let json = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]

        func change(_ side: GitChange.Side) -> GitChange? {
            guard let path = json["path"] as? String else { return nil }
            let rows = side == .staged ? model.staged : model.unstaged
            return rows.first { Self.path(of: $0) == path }
        }

        switch (request.method, request.path) {
        case ("POST", "/git/select"):
            let side: GitChange.Side = json["side"] as? String == "staged" ? .staged : .workingTree
            guard let row = change(side) else { return LocalHTTP.Response(status: 404, error: "no such row") }
            model.select(row)
        case ("POST", "/git/selectCommit"):
            guard let index = json["index"] as? Int, model.commits.indices.contains(index)
            else { return LocalHTTP.Response(status: 404, error: "no such commit") }
            model.selectCommit(model.commits[index])
        case ("POST", "/git/stage"):
            guard let row = change(.workingTree) else { return LocalHTTP.Response(status: 404, error: "no such row") }
            model.stage(row.entry)
        case ("POST", "/git/unstage"):
            guard let row = change(.staged) else { return LocalHTTP.Response(status: 404, error: "no such row") }
            model.unstage(row.entry)
        case ("POST", "/git/discard"):
            guard let row = change(.workingTree) else { return LocalHTTP.Response(status: 404, error: "no such row") }
            model.discard(row.entry)
        case ("POST", "/git/refresh"):
            Task { await model.refresh() }
        case ("POST", "/git/stageAll"):
            model.stageAll()
        case ("POST", "/git/commit"):
            guard let message = json["message"] as? String
            else { return LocalHTTP.Response(status: 400, error: "need {message}") }
            model.commitMessage = message
            Task { await model.commitStaged() }
        default:
            return nil
        }
        return LocalHTTP.Response(json: ["ok": true])
    }

    private static func path(of change: GitChange) -> String {
        guard let delta = change.delta else { return "" }
        return delta.newFile.path.isEmpty ? delta.oldFile.path : delta.newFile.path
    }

    @MainActor
    private func gitStateJSON(_ model: GitRepoModel) -> [String: Any] {
        func rows(_ changes: [GitChange]) -> [[String: Any]] {
            changes.map { change in
                let stats = model.lineStats[change]
                return [
                    "path": Self.path(of: change),
                    "additions": stats?.additions ?? 0,
                    "deletions": stats?.deletions ?? 0,
                ]
            }
        }
        var json: [String: Any] = [
            "open": true,
            "repo": model.repoURL?.path ?? "",
            "staged": rows(model.staged),
            "unstaged": rows(model.unstaged),
            "commits": model.commits.map(\.summary),
            "patchHunks": model.patch?.hunks.count ?? 0,
            "refreshes": model.refreshCount,
        ]
        json["branch"] = model.currentBranch
        json["selectedPath"] = model.selectedPath
        json["error"] = model.errorMessage
        return json
    }
}
