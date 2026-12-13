import Foundation
import XCTest
@testable import PigeonReplica

/// Reflowing a frame to the phone's width, checked on frames the real VT
/// core produced: the lines stay the same lines, no row is wider than the
/// phone, wide characters stay whole, and the cursor stays on its
/// character.
final class ReflowTests: XCTestCase {
    private func frame(cols: UInt16 = 40, rows: UInt16 = 10, _ output: String) throws -> ScreenFrame {
        let replica = try ReplicaTerminal(cols: cols, rows: rows)
        replica.write(Data(output.utf8))
        let screen = ReplicaScreen()
        screen.update(from: replica)
        return screen.frame
    }

    /// The invariants every reflow keeps.
    private func checkInvariants(_ source: ScreenFrame, columns: Int, file: StaticString = #filePath, line: UInt = #line) -> ReflowedFrame {
        let reflowed = source.reflowed(toColumns: columns)
        let frame = reflowed.frame
        XCTAssertEqual(frame.cols, columns, file: file, line: line)
        XCTAssertEqual(frame.rows.count, frame.wraps.count, file: file, line: line)
        XCTAssertEqual(frame.rows.count, reflowed.sources.count, file: file, line: line)
        for (y, row) in frame.rows.enumerated() {
            XCTAssertEqual(row.count, columns, "row \(y) width", file: file, line: line)
            for (x, cell) in row.enumerated() where cell.width == 2 {
                XCTAssertTrue(x + 1 < row.count && row[x + 1].width == 0,
                              "wide character at \(x),\(y) split", file: file, line: line)
            }
        }
        XCTAssertEqual(frame.logicalLines, source.logicalLines, "lines changed", file: file, line: line)
        if let cursor = source.cursor {
            let text = source.rows[cursor.y][cursor.x].text
            guard let moved = frame.cursor else {
                XCTFail("cursor lost", file: file, line: line)
                return reflowed
            }
            XCTAssertEqual(frame.rows[moved.y][moved.x].text, text, "cursor moved off its character",
                           file: file, line: line)
        }
        return reflowed
    }

    func testShortLinesStayAsTheyAre() throws {
        let source = try frame("one\r\ntwo\r\n$ ")
        let reflowed = checkInvariants(source, columns: 20)
        XCTAssertEqual(reflowed.frame.rows.prefix(3).map(Self.text), ["one", "two", "$"])
        XCTAssertEqual(reflowed.frame.cursor?.x, 2)
        XCTAssertEqual(reflowed.frame.cursor?.y, 2)
    }

    func testALongLineWrapsAtTheNewWidth() throws {
        let long = String((0..<35).map { Character(UnicodeScalar(UInt8(97 + $0 % 26))) })
        let source = try frame(long + "\r\nend")
        let reflowed = checkInvariants(source, columns: 12)
        XCTAssertEqual(reflowed.frame.rows.prefix(4).map(Self.text),
                       [String(long.prefix(12)), String(long.dropFirst(12).prefix(12)), String(long.dropFirst(24)), "end"])
        XCTAssertEqual(reflowed.frame.wraps.prefix(4), [true, true, false, false])
        XCTAssertEqual(reflowed.sources.prefix(4), [0, 0, 0, 1])
    }

    func testSoftWrappedRowsJoinBeforeRewrapping() throws {
        // 50 characters on a 40-column terminal: two rows, soft wrapped.
        let long = String(repeating: "0123456789", count: 5)
        let source = try frame(long + "\r\n$ ")
        XCTAssertEqual(source.wraps.prefix(2), [true, false])
        let reflowed = checkInvariants(source, columns: 25)
        XCTAssertEqual(reflowed.frame.rows.prefix(2).map(Self.text), [String(long.prefix(25)), String(long.suffix(25))])
        // Wider than the source: the soft wrap goes away.
        let wide = checkInvariants(source, columns: 60)
        XCTAssertEqual(Self.text(wide.frame.rows[0]), long)
    }

    func testWideCharactersNeverSplit() throws {
        // 9 narrow + CJK: at width 10 the first wide character doesn't fit.
        let source = try frame("abcdefghi中文宽字符\r\n")
        let reflowed = checkInvariants(source, columns: 10)
        XCTAssertEqual(Self.text(reflowed.frame.rows[0]), "abcdefghi")
        XCTAssertTrue(reflowed.frame.wraps[0])
        XCTAssertEqual(Self.text(reflowed.frame.rows[1]), "中文宽字符")
    }

    func testAWideCharacterAtTheSourceWrapPointRejoins() throws {
        // 39 narrow then a wide character on a 40-column terminal: the VT
        // core leaves a spacer in column 40 and wraps the wide one.
        let source = try frame(String(repeating: "x", count: 39) + "中y")
        XCTAssertTrue(source.wraps[0])
        let reflowed = checkInvariants(source, columns: 50)
        XCTAssertEqual(Self.text(reflowed.frame.rows[0]), String(repeating: "x", count: 39) + "中y")
    }

    func testATypedPromptPastThePhoneWidthKeepsTheCursor() throws {
        let source = try frame("$ " + String(repeating: "w", count: 30))
        let reflowed = checkInvariants(source, columns: 12)
        XCTAssertEqual(reflowed.frame.cursor?.y, 2)
        XCTAssertEqual(reflowed.frame.cursor?.x, 32 - 24)
    }

    func testTheCursorPastTrailingBlanksStays() throws {
        let source = try frame("$ ls   \u{1b}[3D")
        XCTAssertEqual(source.cursor?.x, 7 - 3)
        let reflowed = checkInvariants(source, columns: 12)
        XCTAssertEqual(reflowed.frame.cursor?.x, 4)
    }

    func testColoredBackgroundsAreNotTrimmed() throws {
        let source = try frame("\u{1b}[44m    \u{1b}[0m\r\n")
        let reflowed = checkInvariants(source, columns: 3)
        XCTAssertEqual(reflowed.frame.rows[0].filter { $0.background != nil }.count, 3)
        XCTAssertEqual(reflowed.frame.rows[1].filter { $0.background != nil }.count, 1)
    }

    func testOverscanRowsCountAbove() throws {
        let replica = try ReplicaTerminal(cols: 20, rows: 3)
        replica.write(Data((1...10).map { "line \($0) " + String(repeating: "-", count: 10) }.joined(separator: "\r\n").utf8))
        let screen = ReplicaScreen()
        screen.overscanAbove = 2
        screen.update(from: replica)
        XCTAssertEqual(screen.frame.rowsAbove, 2)
        let reflowed = checkInvariants(screen.frame, columns: 10)
        // Every source row is 17-18 characters: two phone rows each.
        XCTAssertEqual(reflowed.frame.rowsAbove, 4)
    }

    private static func text(_ row: [ScreenFrame.Cell]) -> String {
        var line = ""
        for cell in row where cell.width != 0 { line += cell.text.isEmpty ? " " : cell.text }
        while line.last == " " { line.removeLast() }
        return line
    }
}
