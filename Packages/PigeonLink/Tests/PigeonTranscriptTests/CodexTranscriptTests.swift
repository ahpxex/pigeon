import Foundation
import PigeonLink
@testable import PigeonTranscript
import XCTest

/// A synthetic Codex rollout. Shapes follow what Codex 0.177 writes; the
/// content is made up. Raw model items (`response_item`) are written too,
/// as Codex does, so the reader is seen to skip them.
struct CodexFixture {
    var lines: [String] = []
    private var counter = 0
    private(set) var turn = "turn0"
    /// Codex's ids are unique across rollouts; fixtures for several
    /// files set this apart.
    var prefix = ""

    private mutating func write(_ entry: [String: Any]) {
        var entry = entry
        entry["timestamp"] = "2026-12-14T00:00:00.000Z"
        lines.append(String(decoding: try! JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self))
    }

    mutating func event(_ payload: [String: Any]) {
        write(["type": "event_msg", "payload": payload])
    }

    mutating func meta() {
        write(["type": "session_meta", "payload": ["id": "019b0000-0000-7000-8000-000000000000", "cwd": "/tmp/x",
                                                   "originator": "codex_cli_rs", "cli_version": "0.177.0"]])
    }

    @discardableResult
    mutating func item(_ fields: [String: Any], id: String? = nil) -> String {
        counter += 1
        let id = id ?? "\(prefix)item\(counter)"
        var item = fields
        item["id"] = id
        // The raw layer comes first, as in a real rollout.
        write(["type": "response_item", "payload": ["type": "message", "role": "assistant",
                                                    "content": [["type": "output_text", "text": "raw \(id)"]]]])
        event(["type": "item_completed", "thread_id": "th", "turn_id": turn, "item": item,
               "started_at_ms": 1, "completed_at_ms": 2])
        return id
    }

    mutating func startTurn() {
        counter += 1
        turn = "\(prefix)turn\(counter)"
        event(["type": "task_started", "turn_id": turn, "turn_attribution": ["turn_trigger": "user"]])
    }

    mutating func prompt(_ text: String) {
        startTurn()
        item(["type": "UserMessage", "client_id": "c", "content": [["type": "text", "text": text, "text_elements": []]]])
    }

    mutating func reply(_ text: String, phase: String = "final_answer") {
        item(["type": "AgentMessage", "content": [["type": "Text", "text": text]], "phase": phase])
    }

    mutating func command(_ script: String, output: String, exit: Int = 0, status: String = "completed") {
        item(["type": "CommandExecution", "process_id": "p", "command": ["/bin/zsh", "-lc", script], "cwd": "/tmp/x",
              "parsed_cmd": [["type": "unknown", "cmd": script]], "source": "agent", "status": status,
              "aggregated_output": output, "exit_code": exit, "duration": ["secs": 0, "nanos": 1]])
    }

    func transcript(startingMidFile: Bool = false) -> CodexTranscript {
        let transcript = CodexTranscript()
        if startingMidFile { transcript.startsMidFile() }
        for line in lines { transcript.ingest(Data(line.utf8)) }
        return transcript
    }
}

final class CodexTranscriptTests: XCTestCase {
    private func window(_ fixture: CodexFixture, limit: Int = 200, budget: Int = 1 << 20) -> TranscriptWindow {
        fixture.transcript().window(limit: limit, budget: budget)
    }

    func testTurnWithCommandsAndRawItemsLeftOut() throws {
        var f = CodexFixture()
        f.meta()
        f.prompt("what's in here")
        f.item(["type": "Reasoning", "summary_text": [], "raw_content": []])
        f.reply("Looking.", phase: "commentary")
        f.command("ls -la", output: "a\nb\n")
        f.command("cat missing", output: "cat: missing: No such file or directory\n", exit: 1, status: "failed")
        f.command("false", output: "", exit: 1)
        f.reply("Two files.")
        f.event(["type": "task_complete", "turn_id": f.turn, "last_agent_message": "Two files."])
        let w = window(f)
        XCTAssertEqual(w.kinds, ["prompt:what's in here", "thinking", "text:Looking.", "tool:Shell:done",
                                 "tool:Shell:failed", "tool:Shell:failed", "text:Two files."])
        XCTAssertFalse(w.hasOlder)
        let ls = try XCTUnwrap(w.tool(3))
        XCTAssertEqual(ls.summary, "ls -la")
        XCTAssertNil(ls.detail)
        XCTAssertEqual(ls.output?.head, "a\nb\n")
        XCTAssertNil(try XCTUnwrap(w.tool(5)).output, "empty output isn't shown")
    }

    func testCommandOutputIsCleanedAndScriptsKeepEverything() throws {
        var f = CodexFixture()
        let script = "for f in *; do\n  echo \"$f\"\ndone \u{202E}"
        f.command(script, output: "\u{1B}[32mok\u{1B}[0m\n10%\r50%\r100%\n")
        f.item(["type": "CommandExecution", "command": ["git", "status"], "status": "completed",
                "aggregated_output": "", "exit_code": 0])
        let w = window(f)
        let loop = try XCTUnwrap(w.tool(0))
        XCTAssertEqual(loop.output?.head, "ok\n100%\n")
        XCTAssertFalse(loop.summary.contains("\n"))
        XCTAssertEqual(loop.detail?.head, "for f in *; do\n  echo \"$f\"\ndone \\u{202E}")
        XCTAssertEqual(try XCTUnwrap(w.tool(1)).summary, "git status", "argv that isn't a shell script")
    }

    func testFileChangesAreOneToolPerPathWithDiffs() throws {
        var f = CodexFixture()
        f.item(["type": "FileChange", "status": "completed", "stdout": "", "stderr": "", "changes": [
            "/tmp/x/b.txt": ["type": "update", "move_path": NSNull(),
                             "unified_diff": "--- a/b.txt\n+++ b/b.txt\n@@ -3,2 +3,2 @@\n keep\n-old\n+new\n\\ No newline at end of file\n"],
            "/tmp/x/a.txt": ["type": "add", "content": "one\ntwo\n"],
            "/tmp/x/c.txt": ["type": "update", "move_path": "/tmp/x/d.txt", "unified_diff": "@@ -1 +1 @@\n-x\n+y\n"],
        ]], id: "fc")
        let w = window(f)
        XCTAssertEqual(w.kinds, ["tool:Add:done", "tool:Edit:done", "tool:Edit:done"])
        XCTAssertEqual(w.items.map(\.id), ["fc", "fc#1", "fc#2"])
        let add = try XCTUnwrap(w.tool(0))
        XCTAssertEqual(add.summary, "/tmp/x/a.txt")
        XCTAssertEqual(add.diff, [Link.Agent.Hunk(oldStart: 0, newStart: 1, lines: ["+one", "+two"])])
        let edit = try XCTUnwrap(w.tool(1))
        XCTAssertEqual(edit.diff, [Link.Agent.Hunk(oldStart: 3, newStart: 3, lines: [" keep", "-old", "+new"])])
        XCTAssertEqual(try XCTUnwrap(w.tool(2)).summary, "/tmp/x/c.txt → /tmp/x/d.txt")
    }

    func testFailedFileChangeShowsWhy() throws {
        var f = CodexFixture()
        f.item(["type": "FileChange", "status": "failed", "stdout": "", "stderr": "patch rejected",
                "changes": ["/tmp/x/a.txt": ["type": "update", "unified_diff": "@@ -1 +1 @@\n-a\n+b\n"]]])
        let tool = try XCTUnwrap(window(f).tool(0))
        XCTAssertEqual(tool.status, .failed)
        XCTAssertEqual(tool.output?.head, "patch rejected")
    }

    func testLongDiffIsCapped() throws {
        var f = CodexFixture()
        let lines = (0..<500).map { "+line \($0)" }.joined(separator: "\n")
        f.item(["type": "FileChange", "status": "completed",
                "changes": ["/tmp/x/a.txt": ["type": "update", "unified_diff": "@@ -0,0 +1,500 @@\n" + lines]]])
        let diff = try XCTUnwrap(window(f).tool(0)?.diff)
        XCTAssertEqual(diff.first?.lines.count, 200)
        XCTAssertEqual(diff.first?.omitted, 300)
    }

    func testMCPWebSearchImagesAndOtherItems() throws {
        var f = CodexFixture()
        f.item(["type": "McpToolCall", "server": "docs", "tool": "search", "arguments": ["q": "swift"],
                "status": "completed", "result": ["content": [["type": "text", "text": "found it"]]]])
        f.item(["type": "McpToolCall", "server": "docs", "tool": "fetch", "arguments": [:],
                "status": "completed", "result": ["content": [["type": "text", "text": "nope"]], "isError": true]])
        f.item(["type": "Extension", "kind": "web.search", "query": "codex rollout", "action": ["type": "search"], "results": []])
        f.item(["type": "Extension", "kind": "web.search", "query": "", "action": ["type": "open_page"]])
        f.item(["type": "Extension", "kind": "image_gen.generation", "revisedPrompt": "a pigeon", "status": "completed",
                "failure": NSNull(), "savedPath": "/tmp/x/p.png"])
        f.item(["type": "Extension", "kind": "clock.sleep", "durationMs": 1000])
        f.item(["type": "ImageView", "path": "/tmp/x/shot.png"])
        f.item(["type": "SomethingNew", "x": 1])
        let w = window(f)
        XCTAssertEqual(w.kinds, ["tool:docs.search:done", "tool:docs.fetch:failed", "tool:Web search:done",
                                 "tool:Web search:done", "tool:Image:done", "tool:Sleep:done", "tool:View image:done"])
        XCTAssertEqual(w.tool(0)?.summary, #"{"q":"swift"}"#)
        XCTAssertEqual(w.tool(0)?.output?.head, "found it")
        XCTAssertEqual(w.tool(2)?.summary, "codex rollout")
        XCTAssertEqual(w.tool(3)?.summary, "open_page")
        XCTAssertEqual(w.tool(5)?.summary, "1 s")
        XCTAssertEqual(w.tool(6)?.summary, "/tmp/x/shot.png")
    }

    func testPromptsAnswersImagesAndQuestions() {
        var f = CodexFixture()
        f.startTurn()
        f.item(["type": "UserMessage", "content": [["type": "text", "text": "look at this"],
                                                     ["type": "local_image", "path": "/tmp/x/a.png"]]])
        f.reply("Which one?")
        f.item(["type": "AgentMessage", "content": [["type": "Text", "text": "Pick:"]], "phase": "final_answer",
                "questions": [["title": "Colour", "options": ["red", "blue"]]]])
        f.startTurn()
        f.item(["type": "UserMessage", "content": [
            ["type": "text", "text": "<send_user_message_question_reply>\nblue\n</send_user_message_question_reply>"]]])
        f.item(["type": "UserMessage", "content": [["type": "text", "text": "  \n"]]])
        XCTAssertEqual(window(f).kinds, ["prompt:look at this\n[Image]", "text:Which one?",
                                         "text:Pick:\n\n**Colour**\n- red\n- blue", "prompt:blue"])
    }

    func testInterruptionsAndCompaction() {
        var f = CodexFixture()
        f.prompt("one")
        f.command("sleep 100", output: "", exit: 130, status: "failed")
        f.event(["type": "turn_aborted", "turn_id": f.turn, "reason": "interrupted"])
        f.prompt("two")
        f.event(["type": "turn_aborted", "turn_id": f.turn, "reason": "replaced"])
        f.item(["type": "ContextCompaction"])
        f.lines.append(#"{"type":"compacted","payload":{"message":"summary of before"}}"#)
        f.prompt("three")
        XCTAssertEqual(window(f).kinds, ["prompt:one", "tool:Shell:failed", "notice:Interrupted", "prompt:two",
                                         "notice:Turn ended: replaced", "notice:Conversation compacted", "prompt:three"])
    }

    func testTextIsMadeSafe() {
        var f = CodexFixture()
        f.prompt("hi\u{1B}]52;c;eA==\u{07}")
        f.reply("done\u{9B}2J 👨‍👩‍👧")
        XCTAssertEqual(window(f).kinds, ["prompt:hi]52;c;eA==", "text:done2J 👨‍👩‍👧"])
    }

    func testWindowLimitAndMidFileReads() {
        var f = CodexFixture()
        for index in 0..<10 { f.prompt("p\(index)") }
        let limited = window(f, limit: 4)
        XCTAssertEqual(limited.kinds, ["prompt:p6", "prompt:p7", "prompt:p8", "prompt:p9"])
        XCTAssertTrue(limited.hasOlder)
        XCTAssertFalse(limited.cutShort)
        // Read from part-way through with room to spare: there may be
        // more before, and the reader asks for it.
        let mid = f.transcript(startingMidFile: true).window(limit: 200, budget: 1 << 20)
        XCTAssertEqual(mid.items.count, 10)
        XCTAssertTrue(mid.hasOlder)
        XCTAssertTrue(mid.cutShort)
        let whole = window(f)
        XCTAssertFalse(whole.hasOlder)
        XCTAssertFalse(whole.cutShort)
    }

    func testItemWrittenAgainReplacesItInPlace() {
        var f = CodexFixture()
        f.prompt("one")
        f.item(["type": "AgentMessage", "content": [["type": "Text", "text": "draft"]]], id: "m")
        f.prompt("two")
        f.item(["type": "AgentMessage", "content": [["type": "Text", "text": "final"]]], id: "m")
        XCTAssertEqual(window(f).kinds, ["prompt:one", "text:final", "prompt:two"])
    }

    func testBadLinesAreSkipped() {
        var f = CodexFixture()
        f.prompt("ok")
        f.lines.append("not json")
        f.lines.append(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage"}}}"#)
        f.lines.append(#"{"type":"event_msg","payload":"x"}"#)
        f.lines.append("[1,2]")
        XCTAssertEqual(window(f).kinds, ["prompt:ok"])
    }
}
