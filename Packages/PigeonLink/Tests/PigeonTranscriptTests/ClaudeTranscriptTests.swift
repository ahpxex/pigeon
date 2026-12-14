import Foundation
import PigeonLink
@testable import PigeonTranscript
import XCTest

/// A synthetic Claude Code transcript, entry by entry: each entry's parent
/// is the previous one unless given. Shapes follow what Claude Code 2.1.346
/// writes; the content is made up.
struct Fixture {
    private(set) var lines: [String] = []
    private(set) var last: String?
    private var counter = 0

    @discardableResult
    mutating func add(_ fields: [String: Any], parent: String?? = .none, id: String? = nil) -> String {
        counter += 1
        let uuid = id ?? "u\(counter)"
        var entry = fields
        entry["uuid"] = uuid
        entry["parentUuid"] = (parent ?? last).map { $0 as Any } ?? NSNull()
        entry["sessionId"] = "s"
        lines.append(String(decoding: try! JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self))
        last = uuid
        lastWasAssistant = false
        return uuid
    }

    @discardableResult
    mutating func prompt(_ text: String, parent: String?? = .none) -> String {
        add(["type": "user", "turnOrigin": "human", "promptSource": "typed",
             "message": ["role": "user", "content": text]], parent: parent)
    }

    /// The assistant message entries are part of; a new one starts after
    /// every non-assistant entry, as Claude Code's do.
    private var message = 0
    private var lastWasAssistant = false

    @discardableResult
    mutating func assistant(_ block: [String: Any], parent: String?? = .none) -> String {
        if !lastWasAssistant { message += 1 }
        let id = add(["type": "assistant", "message": ["id": "msg\(message)", "role": "assistant", "content": [block]]],
                     parent: parent)
        lastWasAssistant = true
        return id
    }

    @discardableResult
    mutating func text(_ text: String, parent: String?? = .none) -> String {
        assistant(["type": "text", "text": text], parent: parent)
    }

    @discardableResult
    mutating func tool(_ id: String, _ name: String, _ input: [String: Any], parent: String?? = .none) -> String {
        assistant(["type": "tool_use", "id": id, "name": name, "input": input], parent: parent)
    }

    @discardableResult
    mutating func result(_ id: String, _ content: Any, error: Bool = false, details: Any? = nil,
                         parent: String?? = .none) -> String {
        var fields: [String: Any] = ["type": "user", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": id, "content": content, "is_error": error],
        ]]]
        if let details { fields["toolUseResult"] = details }
        return add(fields, parent: parent)
    }

    @discardableResult
    mutating func attachment(_ attachment: [String: Any]) -> String {
        add(["type": "attachment", "attachment": attachment])
    }

    func transcript() -> ClaudeTranscript {
        let transcript = ClaudeTranscript()
        for line in lines { transcript.ingest(Data(line.utf8)) }
        return transcript
    }
}

extension TranscriptWindow {
    var kinds: [String] {
        items.map { item in
            switch item.content {
            case .prompt(let text): "prompt:\(text)"
            case .text(let text): "text:\(text)"
            case .thinking: "thinking"
            case .tool(let tool): "tool:\(tool.name):\(tool.status.rawValue)"
            case .notice(let text): "notice:\(text)"
            case .unknown: "unknown"
            }
        }
    }

    func tool(_ index: Int) -> Link.Agent.Tool? {
        if case .tool(let tool) = items[index].content { return tool }
        return nil
    }
}

final class ClaudeTranscriptTests: XCTestCase {
    private func window(_ fixture: Fixture, limit: Int = 200, budget: Int = 1 << 20) -> TranscriptWindow {
        fixture.transcript().window(limit: limit, budget: budget)
    }

    func testTurnWithToolsAndContextLeftOut() {
        var f = Fixture()
        f.attachment(["type": "hook_success", "hookName": "SessionStart", "content": "hook said"])
        f.prompt("整理一下这个目录")
        f.attachment(["type": "skill_listing", "content": "…"])
        f.assistant(["type": "thinking", "thinking": "", "signature": "x"])
        f.tool("t1", "Bash", ["command": "ls -la", "description": "List files"])
        f.result("t1", "a\nb", details: ["stdout": "a\nb", "stderr": ""])
        f.add(["type": "user", "isMeta": true, "message": ["role": "user", "content": "<system-reminder>x</system-reminder>"]])
        f.text("**Done**")
        f.add(["type": "system", "subtype": "stop_hook_summary"])
        f.add(["type": "system", "subtype": "turn_duration", "durationMs": 10])
        let w = window(f)
        XCTAssertEqual(w.kinds, ["prompt:整理一下这个目录", "thinking", "tool:Bash:done", "text:**Done**"])
        XCTAssertFalse(w.hasOlder)
        let tool = w.tool(2)
        XCTAssertEqual(tool?.summary, "ls -la")
        XCTAssertEqual(tool?.purpose, "List files")
        XCTAssertEqual(tool?.output, Link.Agent.Clipped(head: "a\nb"))
        // Ids are the transcript's: stable across reads.
        XCTAssertEqual(w.items.map(\.id), ["u2", "u4", "u5", "u8"])
    }

    func testToolWithoutResultIsRunningAndFailuresShow() {
        var f = Fixture()
        f.prompt("go")
        f.tool("t1", "Read", ["file_path": "/x/a.swift", "offset": 10, "limit": 5])
        XCTAssertEqual(window(f).kinds, ["prompt:go", "tool:Read:running"])
        XCTAssertEqual(window(f).tool(1)?.summary, "/x/a.swift (from line 10, 5 lines)")
        f.result("t1", "File does not exist.", error: true)
        let w = window(f)
        XCTAssertEqual(w.kinds, ["prompt:go", "tool:Read:failed"])
        XCTAssertEqual(w.tool(1)?.output?.head, "File does not exist.")
    }

    /// As measured (Claude Code 2.1.346, three parallel Bash calls, the
    /// first slowest): results are written last call first, each hanging
    /// off its own call, and what follows hangs off the last-written result
    /// — the first call's. All three calls stay in the timeline, in order.
    func testParallelCallsWhoseLastResultIsTheFirstCall() {
        var f = Fixture()
        f.prompt("three at once")
        f.assistant(["type": "thinking", "thinking": "", "signature": "s"])
        let a = f.tool("ta", "Bash", ["command": "sleep 3; echo one"])
        let b = f.tool("tb", "Bash", ["command": "echo two"])
        let c = f.tool("tc", "Bash", ["command": "echo three"])
        f.result("tc", "three", parent: .some(c))
        f.result("tb", "two", parent: .some(b))
        f.result("ta", "one", parent: .some(a))
        f.text("done")
        XCTAssertEqual(window(f).kinds, ["prompt:three at once", "thinking", "tool:Bash:done", "tool:Bash:done",
                                         "tool:Bash:done", "text:done"])
        XCTAssertEqual(window(f).items.compactMap { item -> String? in
            if case .tool(let tool) = item.content { tool.summary } else { nil }
        }, ["sleep 3; echo one", "echo two", "echo three"])
        // While they run, the leaf is the last call: all three show.
        var g = Fixture()
        g.prompt("p")
        g.tool("ta", "Bash", ["command": "a"])
        g.tool("tb", "Bash", ["command": "b"])
        g.tool("tc", "Bash", ["command": "c"])
        XCTAssertEqual(window(g).kinds, ["prompt:p", "tool:Bash:running", "tool:Bash:running", "tool:Bash:running"])
    }

    /// Claude Code's own "assistant" messages: the filler after an
    /// interrupted turn isn't shown, an API error is a notice.
    func testSyntheticMessages() {
        var f = Fixture()
        f.prompt("p")
        f.add(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]])
        f.add(["type": "assistant", "message": ["id": "s1", "model": "<synthetic>", "role": "assistant",
                                                "content": [["type": "text", "text": "No response requested."]]]])
        f.prompt("again")
        f.add(["type": "assistant", "isApiErrorMessage": true,
               "message": ["id": "s2", "model": "<synthetic>", "role": "assistant",
                           "content": [["type": "text", "text": "API Error: 529 Overloaded"]]]])
        XCTAssertEqual(window(f).kinds, ["prompt:p", "notice:Interrupted", "prompt:again", "notice:API Error: 529 Overloaded"])
    }

    func testPrintModePromptsArePrompts() {
        var f = Fixture()
        f.add(["type": "user", "turnOrigin": "sdk", "promptSource": "sdk", "message": ["role": "user", "content": "from -p"]])
        XCTAssertEqual(window(f).kinds, ["prompt:from -p"])
    }

    /// Parallel calls chain one after another; each result hangs off its
    /// own call. The first result arriving doesn't drop the second call.
    func testParallelToolCalls() {
        var f = Fixture()
        f.prompt("both")
        let a = f.tool("ta", "Edit", ["file_path": "/p/a"])
        let b = f.tool("tb", "Bash", ["command": "make"])
        f.result("ta", "ok", parent: .some(a))
        XCTAssertEqual(window(f).kinds, ["prompt:both", "tool:Edit:done", "tool:Bash:running"])
        f.result("tb", "built", parent: .some(b))
        f.text("both done")
        XCTAssertEqual(window(f).kinds, ["prompt:both", "tool:Edit:done", "tool:Bash:done", "text:both done"])
    }

    /// Rewinding keeps the old branch in the file; the timeline follows the
    /// new one.
    func testRewindFollowsTheLatestBranch() {
        var f = Fixture()
        f.prompt("one")
        let point = f.text("reply one")
        f.prompt("two")
        f.text("reply two")
        f.prompt("instead", parent: .some(point))
        f.text("reply instead")
        XCTAssertEqual(window(f).kinds, ["prompt:one", "text:reply one", "prompt:instead", "text:reply instead"])
    }

    /// Compaction starts a new root pointing back at the old leaf; the
    /// summary, caveat and command echo after it are left out.
    func testCompactionContinuesIntoEarlierHistory() {
        var f = Fixture()
        f.prompt("before")
        let old = f.text("old reply")
        f.add(["type": "system", "subtype": "compact_boundary", "logicalParentUuid": old,
               "content": "Conversation compacted"], parent: .some(nil))
        f.add(["type": "user", "isCompactSummary": true, "isVisibleInTranscriptOnly": true,
               "message": ["role": "user", "content": "This session is being continued…"]])
        f.add(["type": "user", "isMeta": true, "message": ["role": "user", "content": "<local-command-caveat>…</local-command-caveat>"]])
        f.add(["type": "user", "message": ["role": "user", "content": "<command-name>/compact</command-name>"]])
        f.add(["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Compacted</local-command-stdout>"]])
        f.prompt("after")
        XCTAssertEqual(window(f).kinds, ["prompt:before", "text:old reply", "notice:Conversation compacted", "prompt:after"])
    }

    func testQueuedPromptsNoticesAndInterruptions() {
        var f = Fixture()
        f.prompt("first")
        f.tool("t1", "Bash", ["command": "sleep 8"])
        f.result("t1", "")
        f.attachment(["type": "queued_command", "prompt": "also this", "commandMode": "prompt", "humanTurn": true])
        f.attachment(["type": "queued_command", "prompt": "<task-notification>…", "commandMode": "task-notification"])
        f.text("ok")
        f.add(["type": "user", "promptSource": "system", "origin": ["kind": "task-notification"],
               "message": ["role": "user", "content":
                    "<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n<summary>Background command \"sleep\" completed (exit code 0)</summary>\n</task-notification>"]])
        f.add(["type": "user", "isMeta": true, "promptSource": "system",
               "origin": ["kind": "peer", "handbackReportText": "  done  "],
               "message": ["role": "user", "content": "Another Claude session sent a message:\n<agent-message from=\"a1\">…</agent-message>"]])
        f.add(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]])
        let w = window(f)
        XCTAssertEqual(w.kinds, [
            "prompt:first", "tool:Bash:done", "prompt:also this", "text:ok",
            "notice:Background command \"sleep\" completed (exit code 0)",
            "notice:A background agent reported back:\ndone", "notice:Interrupted",
        ])
        // An empty result is no output, not an empty box.
        XCTAssertNil(w.tool(1)?.output)
    }

    func testPromptWithImageAndUntaggedOldVersions() {
        var f = Fixture()
        f.add(["type": "user", "message": ["role": "user", "content": [
            ["type": "text", "text": "what is this"], ["type": "image", "source": ["data": "AAAA"]],
        ]]])
        f.text("a cat")
        // Without turnOrigin (older versions) plain text is a prompt.
        f.add(["type": "user", "message": ["role": "user", "content": "plain"]])
        // Subagent rows in the main file are never shown.
        f.add(["type": "assistant", "isSidechain": true, "message": ["content": [["type": "text", "text": "side"]]]])
        XCTAssertEqual(window(f).kinds, ["prompt:what is this\n[Image]", "text:a cat", "prompt:plain"])
    }

    /// An edit shows its patch — never the file's original content.
    func testEditShowsPatchNotOriginal() throws {
        var f = Fixture()
        f.prompt("fix")
        f.tool("e1", "Edit", ["file_path": "/p/a.swift", "old_string": "b", "new_string": "c"])
        f.result("e1", "The file /p/a.swift has been updated.", details: [
            "filePath": "/p/a.swift", "originalFile": "SECRET-ORIGINAL", "oldString": "b", "newString": "c",
            "structuredPatch": [["oldStart": 3, "oldLines": 3, "newStart": 3, "newLines": 3,
                                 "lines": ["  a", "-b", "+c", "\tindented"]]],
        ])
        f.tool("w1", "Write", ["file_path": "/p/new.txt", "content": "x\ny\n"])
        f.result("w1", "File created successfully", details: [
            "type": "create", "filePath": "/p/new.txt", "content": "x\ny\n", "structuredPatch": [],
        ])
        let w = window(f)
        let edit = try XCTUnwrap(w.tool(1))
        XCTAssertEqual(edit.diff, [Link.Agent.Hunk(oldStart: 3, newStart: 3, lines: ["  a", "-b", "+c", "\tindented"])])
        XCTAssertNil(edit.output)
        XCTAssertEqual(w.tool(2)?.diff, [Link.Agent.Hunk(oldStart: 0, newStart: 1, lines: ["+x", "+y"])])
        let wire = String(decoding: try JSONEncoder().encode(w.items), as: UTF8.self)
        XCTAssertFalse(wire.contains("SECRET-ORIGINAL"))
    }

    func testBackgroundSubagentLaunchShowsNoInternals() {
        var f = Fixture()
        f.prompt("delegate")
        f.tool("a1", "Agent", ["description": "Run tests", "subagent_type": "general-purpose", "prompt": "run them"])
        f.result("a1", [["type": "text", "text": "Async agent launched successfully. agentId: x (internal ID)"]],
                 details: ["isAsync": true, "status": "async_launched", "agentId": "x"])
        let tool = window(f).tool(1)
        XCTAssertEqual(tool?.summary, "Run tests")
        XCTAssertEqual(tool?.purpose, "general-purpose")
        XCTAssertEqual(tool?.detail?.head, "run them")
        XCTAssertEqual(tool?.output?.head, "Running in the background")
    }

    func testOtherTools() {
        var f = Fixture()
        f.prompt("p")
        f.tool("1", "Grep", ["pattern": "TODO", "path": "src", "glob": "*.ts"])
        f.tool("2", "TodoWrite", ["todos": [["content": "a", "status": "completed"], ["content": "b", "status": "in_progress"]]])
        f.tool("3", "mcp__x__y", ["q": "short"])
        f.tool("4", "WebFetch", ["url": "https://example.com", "prompt": "summarize"])
        let w = window(f)
        XCTAssertEqual(w.tool(1)?.summary, "TODO in src *.ts")
        XCTAssertEqual(w.tool(2)?.summary, "2 to-dos")
        XCTAssertEqual(w.tool(2)?.detail?.head, "☑ a\n◐ b")
        XCTAssertEqual(w.tool(3)?.summary, #"{"q":"short"}"#)
        XCTAssertNil(w.tool(3)?.detail)
        XCTAssertEqual(w.tool(4)?.purpose, "summarize")
    }

    /// Commands show their invisible characters; output loses terminal
    /// escapes and keeps what `\r` left on the line; prose drops controls.
    func testTextIsMadeSafe() {
        var f = Fixture()
        f.prompt("hi\u{1B}]52;c;eA==\u{07}")
        f.tool("1", "Bash", ["command": "rm notes\u{202E}txt.exe\nls"])
        f.result("1", "\u{1B}[31mred\u{1B}[0m\nprogress 10%\rprogress 100%\n\u{1B}]0;title\u{07}end\u{8}")
        f.text("👨‍👩‍👧 ok\u{9B}2J")
        let w = window(f)
        XCTAssertEqual(w.kinds[0], "prompt:hi]52;c;eA==")
        let tool = w.tool(1)
        XCTAssertEqual(tool?.summary, "rm notes\\u{202E}txt.exe ⏎ ls")
        XCTAssertEqual(tool?.detail?.head, "rm notes\\u{202E}txt.exe\nls")
        XCTAssertEqual(tool?.output?.head, "red\nprogress 100%\nend\\u{0008}")
        XCTAssertEqual(w.kinds[2], "text:👨‍👩‍👧 ok2J")
    }

    /// What runs is shown whole: escapes and carriage returns in a command
    /// are spelled out, not applied or stripped.
    func testCommandInputKeepsEverything() {
        var f = Fixture()
        f.prompt("p")
        f.tool("1", "Bash", ["command": "printf 'safe\rrm -rf ~'\n\u{1B}[2Kecho hi"])
        let tool = window(f).tool(1)
        XCTAssertEqual(tool?.detail?.head, "printf 'safe\\u{000D}rm -rf ~'\n\\u{001B}[2Kecho hi")
    }

    /// A prompt the user typed is a prompt even when it quotes what the
    /// agent's own envelopes look like.
    func testTypedPromptQuotingAnEnvelopeStaysAPrompt() {
        var f = Fixture()
        f.prompt("<task-notification> means what?")
        f.prompt("why does it say Another Claude session sent a message: <agent-message from=x>")
        // A system turn that isn't a notification isn't a prompt.
        f.add(["type": "user", "turnOrigin": "system", "message": ["role": "user", "content": "internal"]])
        XCTAssertEqual(window(f).kinds, [
            "prompt:<task-notification> means what?",
            "prompt:why does it say Another Claude session sent a message: <agent-message from=x>",
        ])
    }

    func testLongContentIsCut() throws {
        var f = Fixture()
        f.prompt("p")
        let lines = (1...5000).map { "line \($0)" }.joined(separator: "\n")
        f.tool("1", "Bash", ["command": "seq"])
        f.result("1", lines)
        f.tool("2", "Edit", ["file_path": "/a"])
        f.result("2", "", details: ["structuredPatch": [
            ["oldStart": 1, "newStart": 1, "lines": (0..<150).map { "+\($0)" }],
            ["oldStart": 500, "newStart": 500, "lines": (0..<100).map { "-\($0)" }],
            ["oldStart": 900, "newStart": 900, "lines": (0..<30).map { " \($0)" }],
        ]])
        f.text(String(repeating: "长", count: 40_000))
        let w = window(f)
        let output = try XCTUnwrap(w.tool(1)?.output)
        XCTAssertLessThanOrEqual(output.head.count, ClaudeTools.outputHead)
        XCTAssertTrue(output.head.hasPrefix("line 1\n"))
        XCTAssertTrue(output.tail?.hasSuffix("line 5000") ?? false)
        XCTAssertEqual(output.head.count + (output.tail?.count ?? 0) + output.omitted, lines.count)
        // Cut at line breaks.
        XCTAssertFalse(output.head.hasSuffix("\n"))
        XCTAssertTrue(output.tail?.hasPrefix("line ") ?? false)
        let diff = try XCTUnwrap(w.tool(2)?.diff)
        XCTAssertEqual(diff.map(\.lines.count), [150, 50])
        XCTAssertEqual(diff.map(\.omitted), [0, 50 + 30])
        guard case .text(let text) = w.items[3].content else { return XCTFail() }
        XCTAssertTrue(text.hasSuffix("… (8000 more characters)"))
    }

    func testWindowLimitAndBudget() {
        var f = Fixture()
        for index in 0..<50 { f.prompt("p\(index)"); f.text(String(repeating: "x", count: 1000)) }
        var w = window(f, limit: 10)
        XCTAssertEqual(w.items.count, 10)
        XCTAssertEqual(w.kinds.first, "prompt:p45")
        XCTAssertTrue(w.hasOlder)
        w = window(f, budget: 5_000)
        XCTAssertLessThan(w.items.count, 12)
        XCTAssertTrue(w.hasOlder)
        XCTAssertFalse(window(f).hasOlder)
    }

    func testBadLinesAreSkipped() {
        let t = ClaudeTranscript()
        for line in ["", "not json", "[1,2]", #"{"type":"user"}"#, #"{"uuid":"x","type":"user"}"#] {
            t.ingest(Data(line.utf8))
        }
        XCTAssertEqual(t.window(limit: 10, budget: 1000), .empty)
    }
}
