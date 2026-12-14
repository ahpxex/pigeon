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
        // A Codex name under the Claude Code format is refused too.
        XCTAssertNil(TranscriptLocation.validated(path: day.appendingPathComponent(name).path, sessionID: session,
                                                  format: .claudeCode, root: root))
    }
}
