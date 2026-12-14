import Foundation
import PigeonLink
@testable import PigeonTranscript
import XCTest

final class TranscriptFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pigeon-transcript-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The windows reported so far, read safely from the test thread.
    final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var windows: [TranscriptWindow] = []
        func add(_ window: TranscriptWindow) { lock.lock(); windows.append(window); lock.unlock() }
        var all: [TranscriptWindow] { lock.lock(); defer { lock.unlock() }; return windows }
        var latest: TranscriptWindow? { all.last }
    }

    private func follow(_ url: URL, initialBytes: off_t = 8 << 20,
                        reader: @escaping () -> TranscriptReader = { ClaudeTranscript() }) -> (TranscriptFile, Reports) {
        let reports = Reports()
        let file = TranscriptFile(url: url, initialBytes: initialBytes, reader: reader,
                                  onChange: { reports.add($0) })
        file.start()
        return (file, reports)
    }

    private func wait(_ reports: Reports, file: StaticString = #filePath, line: UInt = #line,
                      until condition: (TranscriptWindow) -> Bool) {
        let deadline = Date().addingTimeInterval(10)  // slow CI runners
        while Date() < deadline {
            if let latest = reports.latest, condition(latest) { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTFail("timed out; latest: \(reports.latest?.kinds ?? [])", file: file, line: line)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    func testFollowsAppendsALineAtATime() throws {
        var f = Fixture()
        f.prompt("one")
        let url = directory.appendingPathComponent("s.jsonl")
        try (f.lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        let (file, reports) = follow(url)
        defer { file.cancel() }
        wait(reports) { $0.kinds == ["prompt:one"] }

        // Half a line waits for the rest; a garbage line is skipped.
        f.text("reply")
        let line = f.lines.last!
        let middle = line.index(line.startIndex, offsetBy: line.count / 2)
        try append("not json\n" + line[..<middle], to: url)
        file.sync {}
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(reports.latest?.kinds, ["prompt:one"])
        try append(line[middle...] + "\n", to: url)
        wait(reports) { $0.kinds == ["prompt:one", "text:reply"] }
        // A change that doesn't change the window isn't reported.
        let count = reports.all.count
        try append(#"{"type":"mode","mode":"x"}"# + "\n", to: url)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(reports.all.count, count)
    }

    func testRewrittenFileIsReadAgain() throws {
        var f = Fixture()
        f.prompt("old")
        f.text("old reply")
        let url = directory.appendingPathComponent("s.jsonl")
        try (f.lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        let (file, reports) = follow(url)
        defer { file.cancel() }
        wait(reports) { $0.items.count == 2 }

        // Replaced (atomic write = rename over it).
        var g = Fixture()
        g.prompt("new")
        try (g.lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        wait(reports) { $0.kinds == ["prompt:new"] }
        // Truncated in place, then written.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.close()
        var h = Fixture()
        h.prompt("again")
        try append(h.lines.joined(separator: "\n") + "\n", to: url)
        wait(reports) { $0.kinds == ["prompt:again"] }
    }

    func testWaitsForTheFileToAppear() throws {
        let url = directory.appendingPathComponent("later.jsonl")
        let (file, reports) = follow(url)
        defer { file.cancel() }
        wait(reports) { $0 == .empty }
        var f = Fixture()
        f.prompt("hello")
        try (f.lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        wait(reports) { $0.kinds == ["prompt:hello"] }
    }

    /// A long transcript is read from near its end, from a line break on.
    func testLongFileIsReadFromNearItsEnd() throws {
        var f = Fixture()
        for index in 0..<200 { f.prompt("p\(index)") }
        let url = directory.appendingPathComponent("s.jsonl")
        try (f.lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        let (file, reports) = follow(url, initialBytes: 2_000)
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        let window = try XCTUnwrap(reports.latest)
        XCTAssertTrue(window.hasOlder)
        XCTAssertEqual(window.kinds.last, "prompt:p199")
        // Prompts only: the window wants more, so reading went back as far
        // as it may (8 × 2 KB), and no further.
        XCTAssertLessThan(window.items.count, 200)
        XCTAssertGreaterThan(window.items.count, 50)
        // Every item is a whole prompt: no line was read from its middle.
        XCTAssertTrue(window.kinds.allSatisfy { $0.hasPrefix("prompt:p") })
    }

    /// A turn whose tool output fills the tail: reading goes further back
    /// until the prompt that started it is in (within 8 × initialBytes).
    func testLongTurnIsReadBackToItsPrompt() throws {
        var f = Fixture()
        f.prompt("old")
        f.text("old reply")
        f.prompt("the long one")
        let big = String(repeating: "x", count: 2_000)
        for index in 0..<10 {
            f.tool("t\(index)", "Bash", ["command": "cat big"])
            f.result("t\(index)", big)
        }
        let url = directory.appendingPathComponent("s.jsonl")
        try (f.lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        // 4 KB holds under two tools' entries; 32 KB (8×) holds the turn.
        let (file, reports) = follow(url, initialBytes: 4_000)
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        let kinds = try XCTUnwrap(reports.latest?.kinds)
        XCTAssertTrue(kinds.contains("prompt:the long one"), "\(kinds)")
        XCTAssertEqual(kinds.filter { $0.hasPrefix("tool:") }.count, 10)
        // Only the reads it needed: one report, not one per span.
        XCTAssertEqual(reports.all.count, 1)
    }

    /// Codex logs no parents, so only the reader being told it starts
    /// mid-file knows there may be more before.
    func testCodexRolloutReadFromPartWay() throws {
        var f = CodexFixture()
        for index in 0..<400 { f.prompt("p\(index)") }
        let url = directory.appendingPathComponent("rollout.jsonl")
        try (f.lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        let (file, reports) = follow(url, initialBytes: 4_000, reader: { CodexTranscript() })
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        let window = try XCTUnwrap(reports.latest)
        XCTAssertTrue(window.hasOlder)
        XCTAssertEqual(window.kinds.last, "prompt:p399")
        XCTAssertLessThan(window.items.count, 200)
        XCTAssertTrue(window.kinds.allSatisfy { $0.hasPrefix("prompt:p") })
        let before = f.lines.count
        f.prompt("p400")
        try append(f.lines[before...].joined(separator: "\n") + "\n", to: url)
        wait(reports) { $0.kinds.last == "prompt:p400" && $0.items.count == window.items.count + 1 }

        let small = directory.appendingPathComponent("small.jsonl")
        try (f.lines.prefix(30).joined(separator: "\n") + "\n").write(to: small, atomically: false, encoding: .utf8)
        let (whole, wholeReports) = follow(small, reader: { CodexTranscript() })
        defer { whole.cancel() }
        wait(wholeReports) { !$0.items.isEmpty }
        XCTAssertEqual(wholeReports.latest?.hasOlder, false)
    }

    // MARK: Codex rewinds

    private let codexSession = "019b2000-0000-7000-8000-000000000001"

    /// A rollout in `day` (under `root`) holding prompts `texts`; with
    /// `base`, it goes on from that thread's first `end` bytes.
    @discardableResult
    private func rollout(_ root: URL, day: String, thread: String?, texts: [String],
                         base: (thread: String, end: Int)? = nil, session: String? = nil,
                         meta extra: [String: Any] = [:]) throws -> (url: URL, ends: [Int]) {
        let codexSession = session ?? self.codexSession
        let folder = root.appendingPathComponent(day)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "rollout-\(day.replacingOccurrences(of: "/", with: "-"))T10-00-00-\(codexSession)"
            + (thread.map { "_\($0)" } ?? "") + ".jsonl"
        var meta: [String: Any] = ["id": codexSession, "session_id": codexSession, "history_mode": "paginated",
                                   "base_instructions": ["text": String(repeating: "i", count: 3000)]]
        if let base { meta["history_base"] = ["thread_id": base.thread, "end_byte_offset": base.end] }
        meta.merge(extra) { $1 }
        var lines = [String(decoding: try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": meta]), as: UTF8.self)]
        var ends: [Int] = []
        var f = CodexFixture()
        f.prefix = (thread ?? "root") + day
        for text in texts { f.prompt(text) }
        // Where each prompt's lines end.
        var size = lines[0].utf8.count + 1
        for line in f.lines {
            lines.append(line)
            size += line.utf8.count + 1
            if line.contains("UserMessage") { ends.append(size) }
        }
        let url = folder.appendingPathComponent(name)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
        return (url, ends)
    }

    private func followCodex(_ url: URL, root: URL, initialBytes: off_t = 8 << 20,
                             session: String? = nil) throws -> (TranscriptFile, Reports) {
        let source = try XCTUnwrap(TranscriptLocation.validated(path: url.path, sessionID: session ?? codexSession,
                                                                format: .codex, root: root))
        let reports = Reports()
        let file = TranscriptFile(url: source.url, initialBytes: initialBytes, reader: source.format.makeReader,
                                  base: source.base(after:of:), onChange: { reports.add($0) })
        file.start()
        return (file, reports)
    }

    /// Rewound twice: the second rewind keeps part of the first's rollout,
    /// which keeps part of the session's first rollout — in another
    /// day's folder. The timeline is the kept parts, then the head.
    func testCodexRewindChainIsReadAsOneConversation() throws {
        let root = directory.appendingPathComponent("sessions")
        let first = try rollout(root, day: "2026/12/12", thread: nil, texts: ["a1", "a2", "a3"])
        let t1 = "019b2000-0000-7000-8000-0000000000a1", t2 = "019b2000-0000-7000-8000-0000000000a2"
        // Rewound to a3: keeps a1, a2.
        let second = try rollout(root, day: "2026/12/14", thread: t1, texts: ["b1", "b2"],
                                 base: (codexSession, first.ends[1]))
        // Rewound to b2: keeps b1 (and what b1's rollout kept).
        let head = try rollout(root, day: "2026/12/14", thread: t2, texts: ["c1"], base: (t1, second.ends[0]))
        let (file, reports) = try followCodex(head.url, root: root)
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        XCTAssertEqual(reports.latest?.kinds, ["prompt:a1", "prompt:a2", "prompt:b1", "prompt:c1"])
        XCTAssertEqual(reports.latest?.hasOlder, false)
        // Appends to the head follow as usual.
        var more = CodexFixture()
        more.prefix = "more"
        more.prompt("c2")
        try append(more.lines.joined(separator: "\n") + "\n", to: head.url)
        wait(reports) { $0.kinds.last == "prompt:c2" }
    }

    /// History that can't be read — gone, outside the root, a link, or
    /// shorter than what's said to be kept — is never passed off as the
    /// whole conversation.
    func testCodexUnreadableHistoryShowsThereIsMore() throws {
        let root = directory.appendingPathComponent("sessions")
        let thread = "019b2000-0000-7000-8000-0000000000b1"
        func check(_ base: (thread: String, end: Int), file: StaticString = #filePath, line: UInt = #line) throws {
            let head = try rollout(root, day: "2026/12/14", thread: thread, texts: ["new"], base: base)
            let (follower, reports) = try followCodex(head.url, root: root)
            defer { follower.cancel() }
            wait(reports, file: file, line: line) { !$0.items.isEmpty }
            XCTAssertEqual(reports.latest?.kinds, ["prompt:new"], file: file, line: line)
            XCTAssertEqual(reports.latest?.hasOlder, true, file: file, line: line)
        }
        // No such rollout.
        try check((codexSession, 100))
        // The session's first rollout, but outside the root.
        let outside = try rollout(directory.appendingPathComponent("elsewhere"), day: "2026/12/12", thread: nil, texts: ["x"])
        try check((codexSession, outside.ends[0]))
        // Linked in from outside.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("2026/12/13"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("2026/12/13/rollout-2026-12-13T10-00-00-\(codexSession).jsonl"),
            withDestinationURL: outside.url)
        try check((codexSession, outside.ends[0]))
        try FileManager.default.removeItem(at: root.appendingPathComponent("2026/12/13"))
        // Shorter than the part said to be kept.
        let short = try rollout(root, day: "2026/12/12", thread: nil, texts: ["s"])
        try check((codexSession, short.ends[0] + 10_000))
    }

    /// `codex fork`: a new session whose history is part of the forked
    /// session's rollout.
    func testCodexForkReadsTheForkedSessionsHistory() throws {
        let root = directory.appendingPathComponent("sessions")
        let parent = try rollout(root, day: "2026/12/12", thread: nil, texts: ["p1", "p2"])
        let child = "019b2000-0000-7000-8000-0000000000f1"
        let fork = try rollout(root, day: "2026/12/14", thread: nil, texts: ["f1"], base: (codexSession, parent.ends[0]),
                               session: child, meta: ["forked_from_id": codexSession])
        let (file, reports) = try followCodex(fork.url, root: root, session: child)
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        XCTAssertEqual(reports.latest?.kinds, ["prompt:p1", "prompt:f1"])
        XCTAssertEqual(reports.latest?.hasOlder, false)
    }

    /// A rollout whose session_meta names another session than its file
    /// name isn't followed back.
    func testCodexRolloutClaimingAnotherSessionIsNotFollowedBack() throws {
        let root = directory.appendingPathComponent("sessions")
        let other = "019b2000-0000-7000-8000-0000000000f2"
        let parent = try rollout(root, day: "2026/12/12", thread: nil, texts: ["theirs"], session: other)
        let head = try rollout(root, day: "2026/12/14", thread: "019b2000-0000-7000-8000-0000000000f3", texts: ["mine"],
                               base: (other, parent.ends[0]), meta: ["id": other, "forked_from_id": other])
        let (file, reports) = try followCodex(head.url, root: root)
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        XCTAssertEqual(reports.latest?.kinds, ["prompt:mine"])
        XCTAssertEqual(reports.latest?.hasOlder, true)
    }

    /// Opened while Codex was still writing the first line: the history
    /// it names is read once the line is complete.
    func testCodexHistoryIsReadOnceTheFirstLineIsComplete() throws {
        let root = directory.appendingPathComponent("sessions")
        let first = try rollout(root, day: "2026/12/12", thread: nil, texts: ["kept", "rewound"])
        let full = try rollout(root, day: "2026/12/14", thread: "019b2000-0000-7000-8000-0000000000d1",
                               texts: ["again"], base: (codexSession, first.ends[0]))
        let content = try Data(contentsOf: full.url)
        try content.prefix(200).write(to: full.url)
        let (file, reports) = try followCodex(full.url, root: root)
        defer { file.cancel() }
        let handle = try FileHandle(forWritingTo: full.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: content.dropFirst(200))
        try handle.close()
        wait(reports) { $0.kinds == ["prompt:kept", "prompt:again"] }
        XCTAssertEqual(reports.latest?.hasOlder, false)
    }

    /// A file in the chain whose first line can't be read may go on from
    /// anything: there may be more.
    func testCodexBaseWithoutAReadableFirstLineShowsThereIsMore() throws {
        let root = directory.appendingPathComponent("sessions")
        let folder = root.appendingPathComponent("2026/12/12")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = folder.appendingPathComponent("rollout-2026-12-12T10-00-00-\(codexSession).jsonl")
        try Data(repeating: UInt8(ascii: "x"), count: (1 << 20) + 10).write(to: base)
        let head = try rollout(root, day: "2026/12/14", thread: "019b2000-0000-7000-8000-0000000000e1",
                               texts: ["new"], base: (codexSession, 100))
        let (file, reports) = try followCodex(head.url, root: root)
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        XCTAssertEqual(reports.latest?.kinds, ["prompt:new"])
        XCTAssertEqual(reports.latest?.hasOlder, true)
    }

    /// A head that fits with history too long to: the history is read
    /// from part-way, back as far as the window wants and the limit
    /// allows, and says there's more.
    func testCodexLongHistoryIsReadFromNearItsEnd() throws {
        let root = directory.appendingPathComponent("sessions")
        let first = try rollout(root, day: "2026/12/12", thread: nil, texts: (0..<300).map { "old\($0)" })
        let head = try rollout(root, day: "2026/12/14", thread: "019b2000-0000-7000-8000-0000000000c1",
                               texts: ["new"], base: (codexSession, first.ends[299]))
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: head.url.path)[.size] as? Int)
        let (file, reports) = try followCodex(head.url, root: root, initialBytes: off_t(size + 4_000))
        defer { file.cancel() }
        wait(reports) { !$0.items.isEmpty }
        let window = try XCTUnwrap(reports.latest)
        XCTAssertTrue(window.hasOlder)
        XCTAssertEqual(window.kinds.last, "prompt:new")
        XCTAssertEqual(window.kinds.dropLast().last, "prompt:old299")
        XCTAssertGreaterThan(window.items.count, 20, "read further back than the first span")
        XCTAssertLessThan(window.items.count, 200)
        XCTAssertTrue(window.kinds.allSatisfy { $0.hasPrefix("prompt:old") || $0 == "prompt:new" })
    }

    func testSymbolicLinkIsNotFollowed() throws {
        let real = directory.appendingPathComponent("real.jsonl")
        var f = Fixture()
        f.prompt("secret")
        try (f.lines.joined(separator: "\n") + "\n").write(to: real, atomically: false, encoding: .utf8)
        let link = directory.appendingPathComponent("s.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let (file, reports) = follow(link)
        defer { file.cancel() }
        file.sync {}
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(reports.latest, .empty)
    }

    func testLocationIsValidated() throws {
        let root = directory.appendingPathComponent("projects")
        let project = root.appendingPathComponent("-tmp-x")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let path = project.appendingPathComponent("abc-123.jsonl").path
        let resolved = URL(fileURLWithPath: String(cString: realpath(project.path, nil)) + "/abc-123.jsonl")

        // Not written yet is fine: the directory is where transcripts go.
        XCTAssertEqual(TranscriptLocation.validated(path: path, sessionID: "abc-123", format: .claudeCode, root: root)?.url, resolved)
        // Named after another session, relative, or a bad session id.
        XCTAssertNil(TranscriptLocation.validated(path: path, sessionID: "other", format: .claudeCode, root: root))
        XCTAssertNil(TranscriptLocation.validated(path: "projects/-tmp-x/abc-123.jsonl", sessionID: "abc-123", format: .claudeCode, root: root))
        XCTAssertNil(TranscriptLocation.validated(path: project.appendingPathComponent("...jsonl").path,
                                                  sessionID: "..", format: .claudeCode, root: root))
        // Outside the root, directly or through a link or `..`.
        let outside = directory.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        XCTAssertNil(TranscriptLocation.validated(path: outside.appendingPathComponent("abc-123.jsonl").path,
                                                  sessionID: "abc-123", format: .claudeCode, root: root))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertNil(TranscriptLocation.validated(path: root.path + "/link/abc-123.jsonl", sessionID: "abc-123", format: .claudeCode, root: root))
        XCTAssertNil(TranscriptLocation.validated(path: root.path + "/../elsewhere/abc-123.jsonl",
                                                  sessionID: "abc-123", format: .claudeCode, root: root))
        // The root itself isn't a project directory... but a file in it is
        // still under it; a file that is a link is refused.
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "/etc/hosts")
        XCTAssertNil(TranscriptLocation.validated(path: path, sessionID: "abc-123", format: .claudeCode, root: root))
        try FileManager.default.removeItem(atPath: path)
        try "".write(toFile: path, atomically: false, encoding: .utf8)
        XCTAssertEqual(TranscriptLocation.validated(path: path, sessionID: "abc-123", format: .claudeCode, root: root)?.url, resolved)
        // A directory where the file should be.
        let dirPath = project.appendingPathComponent("d1.jsonl").path
        try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: false)
        XCTAssertNil(TranscriptLocation.validated(path: dirPath, sessionID: "d1", format: .claudeCode, root: root))
    }

    func testCodexRolloutLocation() throws {
        let root = directory.appendingPathComponent("sessions")
        let day = root.appendingPathComponent("2026/12/14")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let session = "019b1f2e-0000-7000-8000-00000000abcd"
        let name = "rollout-2026-12-14T15-00-00-\(session).jsonl"
        let found = TranscriptLocation.validated(path: day.appendingPathComponent(name).path, sessionID: session,
                                                 format: .codex, root: root)
        XCTAssertEqual(found?.format, .codex)
        XCTAssertEqual(found?.url.lastPathComponent, name)
        // Another session's rollout, a Claude Code name, no time part.
        XCTAssertNil(TranscriptLocation.validated(path: day.appendingPathComponent(name).path, sessionID: "other",
                                                  format: .codex, root: root))
        XCTAssertNil(TranscriptLocation.validated(path: day.appendingPathComponent("\(session).jsonl").path,
                                                  sessionID: session, format: .codex, root: root))
        XCTAssertNil(TranscriptLocation.validated(path: day.appendingPathComponent("rollout-\(session).jsonl").path,
                                                  sessionID: session, format: .codex, root: root))
        // A rewind's rollout: the session, then the new thread.
        let fork = "rollout-2026-12-14T15-20-00-\(session)_019b1f2f-1111-7000-8000-000000000001.jsonl"
        XCTAssertNotNil(TranscriptLocation.validated(path: day.appendingPathComponent(fork).path, sessionID: session,
                                                     format: .codex, root: root))
        XCTAssertEqual(TranscriptFormat.codexThread(fork, session: session), "019b1f2f-1111-7000-8000-000000000001")
        XCTAssertEqual(TranscriptFormat.codexThread(name, session: session), session)
        // Not when the session sits in the thread's place, the time is
        // malformed, or the thread is empty or odd.
        for bad in ["rollout-2026-12-14T15-20-00-other_\(session).jsonl",
                    "rollout-2026-12-14-15-20-00-\(session).jsonl",
                    "rollout-2026-12-14T15-20-0-\(session).jsonl",
                    "rollout-2026-12-14T15-20-00-\(session)_.jsonl",
                    "rollout-2026-12-14T15-20-00-\(session)_a.b.jsonl",
                    "rollout-2026-12-14T15-20-00-\(session)x.jsonl"] {
            XCTAssertNil(TranscriptLocation.validated(path: day.appendingPathComponent(bad).path, sessionID: session,
                                                      format: .codex, root: root), bad)
        }
        // A Codex name under the Claude Code format is refused too.
        XCTAssertNil(TranscriptLocation.validated(path: day.appendingPathComponent(name).path, sessionID: session,
                                                  format: .claudeCode, root: root))
    }

    func testPiSessionIsLocatedAndFollowed() throws {
        let root = directory.appendingPathComponent("pi-sessions")
        let project = root.appendingPathComponent("--tmp-x--")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let session = "019b2f4c-1d2e-7a00-8000-0123456789ab"
        let name = "2026-12-14T08-30-00-123Z_\(session).jsonl"
        let path = project.appendingPathComponent(name).path
        let source = try XCTUnwrap(TranscriptLocation.validated(path: path, sessionID: session, format: .pi, root: root))
        XCTAssertEqual(source.format, .pi)
        // Another session's file, or a name of another agent's format.
        XCTAssertNil(TranscriptLocation.validated(path: path, sessionID: "other", format: .pi, root: root))
        XCTAssertNil(TranscriptLocation.validated(path: project.appendingPathComponent("\(session).jsonl").path,
                                                  sessionID: session, format: .pi, root: root))
        XCTAssertNil(TranscriptLocation.validated(path: path, sessionID: session, format: .claudeCode, root: root))

        // Not written until the first message; then followed as it grows.
        let reports = Reports()
        let file = TranscriptFile(source: source, onChange: { reports.add($0) })
        file.start()
        defer { file.cancel() }
        var fixture = PiFixture()
        fixture.prompt("hello")
        try (fixture.lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: false, encoding: .utf8)
        wait(reports) { $0.items.map(\.content) == [.prompt("hello")] }
        let count = fixture.lines.count
        fixture.reply("hi there")
        try append(fixture.lines[count...].joined(separator: "\n") + "\n", to: URL(fileURLWithPath: path))
        wait(reports) { $0.items.map(\.content) == [.prompt("hello"), .text("hi there")] }
    }
}
