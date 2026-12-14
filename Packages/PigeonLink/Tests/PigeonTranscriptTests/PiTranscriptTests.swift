import Foundation
import PigeonLink
@testable import PigeonTranscript
import XCTest

/// A synthetic pi session file. Shapes follow what pi 1.9 writes; the
/// content is made up.
struct PiFixture {
    var lines: [String] = []
    private var counter = 0
    /// The entry the next one hangs off (pi's leaf).
    var leaf: String?

    init(header: Bool = true) {
        if header {
            write(["type": "session", "version": 3, "id": "019b0000-0000-7000-8000-00000000abcd",
                   "timestamp": "2026-12-14T00:00:00.000Z", "cwd": "/tmp/x"])
        }
    }

    private mutating func write(_ entry: [String: Any]) {
        lines.append(String(decoding: try! JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self))
    }

    @discardableResult
    mutating func entry(_ type: String, _ fields: [String: Any] = [:], parent: String?? = .none) -> String {
        counter += 1
        let id = String(format: "e%07x", counter)
        var entry = fields
        entry["type"] = type
        entry["id"] = id
        entry["parentId"] = (parent ?? leaf).map { $0 as Any } ?? NSNull()
        entry["timestamp"] = "2026-12-14T00:00:00.000Z"
        write(entry)
        leaf = id
        return id
    }

    @discardableResult
    mutating func message(_ message: [String: Any], parent: String?? = .none) -> String {
        var message = message
        message["timestamp"] = 1_765_670_400_000
        return entry("message", ["message": message], parent: parent)
    }

    @discardableResult
    mutating func prompt(_ text: String, parent: String?? = .none) -> String {
        message(["role": "user", "content": text], parent: parent)
    }

    @discardableResult
    mutating func assistant(_ blocks: [[String: Any]], stop: String = "stop", error: String? = nil) -> String {
        var message: [String: Any] = ["role": "assistant", "content": blocks, "api": "openai-completions",
                                      "provider": "test", "model": "m", "stopReason": stop, "usage": [:]]
        message["errorMessage"] = error
        return self.message(message)
    }

    @discardableResult
    mutating func reply(_ text: String) -> String {
        assistant([["type": "text", "text": text]])
    }

    static func call(_ id: String, _ name: String, _ arguments: [String: Any]) -> [String: Any] {
        ["type": "toolCall", "id": id, "name": name, "arguments": arguments]
    }

    @discardableResult
    mutating func result(_ id: String, _ name: String, _ text: String, error: Bool = false,
                         details: [String: Any]? = nil) -> String {
        var message: [String: Any] = ["role": "toolResult", "toolCallId": id, "toolName": name,
                                      "content": [["type": "text", "text": text]], "isError": error]
        message["details"] = details
        return self.message(message)
    }

    func transcript() -> PiTranscript {
        let transcript = PiTranscript()
        for line in lines { transcript.ingest(Data(line.utf8)) }
        return transcript
    }
}

final class PiTranscriptTests: XCTestCase {
    private func window(_ fixture: PiFixture, limit: Int = 200, budget: Int = 1 << 20) -> TranscriptWindow {
        fixture.transcript().window(limit: limit, budget: budget)
    }

    private func tool(_ item: Link.Agent.Item) -> Link.Agent.Tool? {
        if case .tool(let tool) = item.content { return tool }
        return nil
    }

    func testTurnWithToolsInOrder() throws {
        var fixture = PiFixture()
        fixture.entry("model_change", ["provider": "test", "modelId": "m"])
        fixture.message(["role": "system", "content": "You are pi."])
        fixture.entry("thinking_level_change", ["thinkingLevel": "high"])
        fixture.prompt("list the files")
        fixture.assistant([["type": "thinking", "thinking": "let me look", "thinkingSignature": "s"],
                           ["type": "text", "text": "Looking."],
                           PiFixture.call("c1", "bash", ["command": "ls -la", "timeout": 30]),
                           PiFixture.call("c2", "read", ["path": "README.md", "offset": 10, "limit": 5])],
                          stop: "toolUse")
        fixture.result("c1", "bash", "a\nb\n")
        fixture.result("c2", "read", "line ten")
        fixture.reply("Two files.")

        let window = window(fixture)
        XCTAssertFalse(window.hasOlder)
        XCTAssertEqual(window.items.count, 6)
        XCTAssertEqual(window.items[0].content, .prompt("list the files"))
        XCTAssertEqual(window.items[1].content, .thinking)
        XCTAssertEqual(window.items[2].content, .text("Looking."))
        let bash = try XCTUnwrap(tool(window.items[3]))
        XCTAssertEqual(bash.name, "bash")
        XCTAssertEqual(bash.summary, "ls -la")
        XCTAssertEqual(bash.status, .done)
        XCTAssertEqual(bash.output?.head, "a\nb\n")
        let read = try XCTUnwrap(tool(window.items[4]))
        XCTAssertEqual(read.summary, "README.md (from line 10, 5 lines)")
        XCTAssertEqual(read.output?.head, "line ten")
        XCTAssertEqual(window.items[5].content, .text("Two files."))
        // Pieces of one entry have ids of their own, stable across reads.
        XCTAssertEqual(Set(window.items.map(\.id)).count, 6)
        XCTAssertEqual(window.items.map(\.id), self.window(fixture).items.map(\.id))
    }

    func testEditShowsItsPatchAndWriteItsContent() throws {
        var fixture = PiFixture()
        fixture.prompt("fix it")
        fixture.assistant([PiFixture.call("e1", "edit", ["path": "a.swift", "edits": [["oldText": "x", "newText": "y"]]]),
                           PiFixture.call("w1", "write", ["path": "new.txt", "content": "one\ntwo\n"]),
                           PiFixture.call("e2", "edit", ["path": "b.swift", "edits": []])],
                          stop: "toolUse")
        let patch = "--- a.swift\n+++ a.swift\n@@ -3,3 +3,3 @@\n keep\n-let x = 1\n+let y = 1\n keep\n"
        fixture.result("e1", "edit", "Successfully replaced 1 block(s).",
                       details: ["diff": "  3 keep\n- 4 let x = 1\n+ 4 let y = 1", "firstChangedLine": 4, "patch": patch])
        fixture.result("w1", "write", "Successfully wrote 8 bytes to new.txt")
        fixture.result("e2", "edit", "Could not find the text to replace", error: true, details: [:])

        let window = window(fixture)
        let edit = try XCTUnwrap(tool(window.items[1]))
        XCTAssertEqual(edit.summary, "a.swift")
        XCTAssertEqual(edit.status, .done)
        XCTAssertNil(edit.output)
        XCTAssertEqual(edit.diff, [Link.Agent.Hunk(oldStart: 3, newStart: 3,
                                                   lines: [" keep", "-let x = 1", "+let y = 1", " keep"])])
        let write = try XCTUnwrap(tool(window.items[2]))
        XCTAssertEqual(write.summary, "new.txt")
        XCTAssertEqual(write.diff, [Link.Agent.Hunk(oldStart: 0, newStart: 1, lines: ["+one", "+two"])])
        let failed = try XCTUnwrap(tool(window.items[3]))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertNil(failed.diff)
        XCTAssertEqual(failed.output?.head, "Could not find the text to replace")
    }

    func testOtherToolsAndUnknownOnesAsJSON() throws {
        var fixture = PiFixture()
        fixture.prompt("go")
        fixture.assistant([PiFixture.call("m1", "mcp", ["tool": "take_screenshot", "args": ["fullPage": true]]),
                           PiFixture.call("m2", "mcp__chrome_devtools", ["tool": "click", "args": ["uid": "1"]]),
                           PiFixture.call("m3", "mcp", ["search": "browser"]),
                           PiFixture.call("s1", "mcpScript", ["code": "await call()"]),
                           PiFixture.call("a1", "subagent", ["agent": "scout", "task": "find the bug"]),
                           PiFixture.call("a2", "subagent", ["tasks": [["agent": "a", "task": "one"], ["agent": "b", "task": "two"]]]),
                           PiFixture.call("x1", "frobnicate", ["level": 3])],
                          stop: "toolUse")
        let tools = window(fixture).items.dropFirst().compactMap(tool)
        XCTAssertEqual(tools.map(\.name), ["mcp", "mcp__chrome_devtools", "mcp", "mcpScript", "subagent", "subagent", "frobnicate"])
        XCTAssertEqual(tools.map(\.summary), ["take_screenshot", "click", #"{"search":"browser"}"#, "Script",
                                              "find the bug", "2 tasks", #"{"level":3}"#])
        XCTAssertEqual(tools[0].detail?.head, "{\n  \"fullPage\" : true\n}")
        XCTAssertEqual(tools[3].detail?.head, "await call()")
        XCTAssertEqual(tools[4].purpose, "scout")
        XCTAssertEqual(tools[5].detail?.head, "a: one\nb: two")
        // No results yet: running (the phone shows that only mid-turn).
        XCTAssertTrue(tools.allSatisfy { $0.status == .running })
    }

    func testTreeBranchFollowsTheLeaf() {
        var fixture = PiFixture()
        fixture.prompt("first")
        let one = fixture.reply("one")
        fixture.prompt("abandoned")
        fixture.reply("old branch")
        // /tree back to after "one", with a summary of the branch left.
        let back = fixture.entry("branch_summary", ["fromId": fixture.leaf!, "summary": "tried something"],
                                 parent: .some(one))
        fixture.prompt("second", parent: .some(back))
        fixture.reply("two")

        let window = window(fixture)
        XCTAssertEqual(window.items.map(\.content), [.prompt("first"), .text("one"), .notice("Came back from another branch"),
                                                     .prompt("second"), .text("two")])
    }

    func testLeafIsTheLastEntryWhateverItIs() {
        var fixture = PiFixture()
        fixture.prompt("first")
        let reply = fixture.reply("one")
        fixture.entry("label", ["targetId": reply, "label": "checkpoint"])
        fixture.entry("session_info", ["name": "my session"])
        fixture.entry("custom", ["customType": "ext", "data": ["n": 1]])
        XCTAssertEqual(window(fixture).items.map(\.content), [.prompt("first"), .text("one")])
    }

    func testCompactionKeepsTheHistoryBeforeIt() {
        var fixture = PiFixture()
        let kept = fixture.prompt("before")
        fixture.reply("old reply")
        fixture.entry("compaction", ["summary": "they talked", "firstKeptEntryId": kept, "tokensBefore": 1000])
        fixture.prompt("after")
        XCTAssertEqual(window(fixture).items.map(\.content), [.prompt("before"), .text("old reply"),
                                                               .notice("Conversation compacted"), .prompt("after")])
    }

    func testShellCommandsExtensionMessagesAndStops() throws {
        var fixture = PiFixture()
        fixture.message(["role": "bashExecution", "command": "git status", "output": "clean\n", "exitCode": 0,
                         "cancelled": false, "truncated": false])
        fixture.message(["role": "bashExecution", "command": "make", "output": "", "exitCode": 2,
                         "cancelled": false, "truncated": false, "excludeFromContext": true])
        fixture.message(["role": "custom", "customType": "ext", "content": "Shown note", "display": true])
        fixture.message(["role": "custom", "customType": "ext", "content": "hidden", "display": false])
        fixture.entry("custom_message", ["customType": "ext", "content": [["type": "text", "text": "Entry note"]], "display": true])
        fixture.entry("custom_message", ["customType": "ext", "content": "hidden too", "display": false])
        fixture.prompt("go")
        fixture.assistant([["type": "text", "text": "partial"]], stop: "aborted")
        fixture.prompt("again")
        fixture.assistant([], stop: "error", error: "429 rate limited")

        let items = window(fixture).items
        let status = try XCTUnwrap(tool(items[0]))
        XCTAssertEqual(status.summary, "git status")
        XCTAssertEqual(status.purpose, "Run by you")
        XCTAssertEqual(status.status, .done)
        XCTAssertEqual(status.output?.head, "clean\n")
        XCTAssertEqual(try XCTUnwrap(tool(items[1])).status, .failed)
        XCTAssertEqual(items.dropFirst(2).map(\.content), [
            .notice("Shown note"), .notice("Entry note"), .prompt("go"), .text("partial"), .notice("Interrupted"),
            .prompt("again"), .notice("The request failed: 429 rate limited"),
        ])
    }

    func testPromptWithImageAndControlCharacters() {
        var fixture = PiFixture()
        fixture.message(["role": "user", "content": [["type": "text", "text": "look\u{1B}[31m here"],
                                                     ["type": "image", "data": "AAAA", "mimeType": "image/png"]]])
        XCTAssertEqual(window(fixture).items.map(\.content), [.prompt("look[31m here\n[Image]")])
    }

    func testWindowLimitsAndPartialFile() {
        var fixture = PiFixture()
        for index in 0..<10 {
            fixture.prompt("p\(index)")
            fixture.reply("r\(index)")
        }
        let limited = window(fixture, limit: 5)
        XCTAssertTrue(limited.hasOlder)
        XCTAssertFalse(limited.cutShort)
        XCTAssertEqual(limited.items.map(\.content), [.text("r7"), .prompt("p8"), .text("r8"), .prompt("p9"), .text("r9")])

        // Read from part-way through: the path stops at a parent not read.
        var partial = PiFixture(header: false)
        partial.lines = Array(fixture.lines.suffix(4))
        let window = window(partial)
        XCTAssertTrue(window.hasOlder)
        XCTAssertTrue(window.cutShort)
        XCTAssertEqual(window.items.count, 4)
    }

    func testFileNames() {
        let session = "019b2f4c-1d2e-7a00-8000-0123456789ab"
        XCTAssertTrue(TranscriptFormat.isPiSession("2026-12-14T08-30-00-123Z_\(session).jsonl", session: session))
        // Ids given with --session-id may hold "_" and ".".
        XCTAssertTrue(TranscriptFormat.isPiSession("2026-12-14T08-30-00-123Z_my_run.2.jsonl", session: "my_run.2"))
        XCTAssertFalse(TranscriptFormat.isPiSession("2026-12-14T08-30-00-123Z_\(session).jsonl", session: "other"))
        XCTAssertFalse(TranscriptFormat.isPiSession("2026-12-14T08-30-00-123Z_x_\(session).jsonl", session: session))
        XCTAssertFalse(TranscriptFormat.isPiSession("2026-12-14T08:30:00.123Z_\(session).jsonl", session: session))
        XCTAssertFalse(TranscriptFormat.isPiSession("2026-12-14T08-30-00-12Z_\(session).jsonl", session: session))
        XCTAssertFalse(TranscriptFormat.isPiSession("\(session).jsonl", session: session))
        XCTAssertFalse(TranscriptFormat.isPiSession("2026-12-14T08-30-00-123Z_\(session).json", session: session))
    }
}
