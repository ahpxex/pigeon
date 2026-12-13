import Foundation
import XCTest
@testable import PigeonReplica

/// The phone's rewrapped view around a place in the scrollback, on frames
/// the real VT core produced.
final class PhoneLayoutTests: XCTestCase {
    private static func text(_ row: [ScreenFrame.Cell]) -> String {
        var line = ""
        for cell in row where cell.width != 0 { line += cell.text.isEmpty ? " " : cell.text }
        while line.last == " " { line.removeLast() }
        return line
    }

    private func capture(_ replica: ReplicaTerminal, above: Int = 0, below: Int = 0) -> ScreenFrame {
        let screen = ReplicaScreen()
        screen.overscanAbove = above
        screen.overscanBelow = below
        screen.update(from: replica)
        return screen.frame
    }

    /// The anchor the phone relies on: scrolled up, the viewport stays on
    /// its rows while output keeps arriving below.
    func testAViewportAboveTheBottomStaysPut() throws {
        let replica = try ReplicaTerminal(cols: 20, rows: 5)
        replica.write(Data((1...30).map { "line \($0)" }.joined(separator: "\r\n").utf8))
        replica.scroll(toRow: 10)
        let before = capture(replica).plainText
        XCTAssertTrue(before.hasPrefix("line 11"), before)
        replica.write(Data((31...60).map { "\r\nline \($0)" }.joined().utf8))
        XCTAssertEqual(replica.scrollbar.offset, 10)
        XCTAssertEqual(capture(replica).plainText, before)
    }

    /// zero, short, a 35-character line (source rows 2-5 at 10 columns),
    /// then more.
    private func longLineReplica() throws -> ReplicaTerminal {
        let replica = try ReplicaTerminal(cols: 10, rows: 4)
        let long = String(repeating: "abcdefghij", count: 3) + "klmno"
        replica.write(Data((["zero", "short", long] + (1...20).map { "after \($0)" }).joined(separator: "\r\n").utf8))
        // The viewport's top is the long line's third row.
        replica.scroll(toRow: 4)
        return replica
    }

    func testALineIsRewrappedFromItsStart() throws {
        let replica = try longLineReplica()
        let layout = PhoneLayout(capture(replica, above: 3), columns: 8)
        XCTAssertFalse(layout.startsMidLine)
        // "short" may continue a line from above: dropped with "zero".
        XCTAssertEqual(layout.sourceRowsAbove, 2)
        XCTAssertEqual(layout.frame.rows.prefix(5).map(Self.text),
                       ["abcdefgh", "ijabcdef", "ghijabcd", "efghijkl", "mno"])
        // The viewport's top row (source row 4) holds the line's
        // characters 20-29: the fourth rewrapped row (24-31) is the first
        // that begins in it.
        XCTAssertEqual(layout.anchor, 3)
        XCTAssertEqual(layout.sources[layout.anchor], 4)
        XCTAssertEqual(layout.frame.wraps.prefix(5), [true, true, true, true, false])
    }

    /// Where the capture begins doesn't change the rows on screen.
    func testTheRowsFromTheAnchorDontDependOnTheCapture() throws {
        let replica = try longLineReplica()
        let near = PhoneLayout(capture(replica, above: 3, below: 2), columns: 8)
        let far = PhoneLayout(capture(replica, above: 6, below: 2), columns: 8)
        XCTAssertEqual(Array(near.frame.rows[near.anchor...]), Array(far.frame.rows[far.anchor...]))
        XCTAssertEqual(Array(near.sources[near.anchor...]), Array(far.sources[far.anchor...]))
    }

    func testACaptureInsideALineSaysSoAndAsksForMore() throws {
        let replica = try longLineReplica()
        // From the line's second row: whether that row starts a line can't
        // be told without the row above it.
        let layout = PhoneLayout(capture(replica, above: 1), columns: 8)
        XCTAssertTrue(layout.startsMidLine)
        XCTAssertEqual(layout.overscanAbove(covering: layout.anchor, margin: 2, current: 1, limit: 100), 16)
        XCTAssertEqual(layout.overscanAbove(covering: layout.anchor, margin: 2, current: 64, limit: 100), 100)

        let whole = PhoneLayout(capture(replica, above: 3), columns: 8)
        // The line starts at source row 2, two rows above the viewport.
        XCTAssertEqual(whole.overscanAbove(covering: whole.anchor, margin: 2, current: 3, limit: 100), 4)
    }

    func testTheEndIsWhereTheContentIs() throws {
        let replica = try ReplicaTerminal(cols: 20, rows: 10)
        replica.write(Data("one\r\n$ ".utf8))
        let layout = PhoneLayout(capture(replica), columns: 12)
        XCTAssertTrue(layout.reachesEnd)
        XCTAssertTrue(layout.reachesTop)
        XCTAssertEqual(layout.frame.rows.map(Self.text), ["one", "$"])
        XCTAssertEqual(layout.frame.cursor?.x, 2)
        XCTAssertEqual(layout.frame.cursor?.y, 1)
        XCTAssertEqual(layout.placement(ratio: layout.ratio).totalRows, 2)
    }

    /// After `clear` the old output is scrollback above the screen; the
    /// screen's top row is where a following view starts.
    func testTheScreenTopIsKnownAtTheEnd() throws {
        let replica = try ReplicaTerminal(cols: 20, rows: 5)
        replica.write(Data((1...12).map { "old \($0)" }.joined(separator: "\r\n").utf8))
        replica.write(Data("\r\n\u{1b}[H\u{1b}[2J$ ".utf8))
        let layout = PhoneLayout(capture(replica, above: 10), columns: 12)
        XCTAssertTrue(layout.reachesEnd)
        let top = try XCTUnwrap(layout.screenTop)
        XCTAssertEqual(Self.text(layout.frame.rows[top]), "$")
        XCTAssertEqual(layout.frame.cursor?.y, top)
        XCTAssertTrue(layout.frame.rows[..<top].contains { Self.text($0) == "old 8" })

        replica.scroll(toRow: 2)
        XCTAssertNil(PhoneLayout(capture(replica, above: 2, below: 1), columns: 12).screenTop)
    }

    func testSomethingLowOnTheScreenIsKept() throws {
        let replica = try ReplicaTerminal(cols: 20, rows: 10)
        // A status line at the bottom, the cursor back at the top.
        replica.write(Data("$ \u{1b}[s\u{1b}[10;1Hstatus\u{1b}[u".utf8))
        let layout = PhoneLayout(capture(replica), columns: 12)
        XCTAssertEqual(layout.frame.rows.count, 10)
        XCTAssertEqual(Self.text(layout.frame.rows[9]), "status")
        XCTAssertEqual(layout.frame.cursor?.y, 0)
    }

    func testRowsBelowAScrolledUpViewport() throws {
        let replica = try ReplicaTerminal(cols: 10, rows: 4)
        replica.write(Data((1...30).map { "l\($0)" }.joined(separator: "\r\n").utf8))
        replica.scroll(toRow: 5)
        let frame = capture(replica, above: 2, below: 3)
        XCTAssertEqual(frame.rowsAbove, 2)
        XCTAssertEqual(frame.rowsBelow, 3)
        XCTAssertEqual(frame.plainText, "l6\nl7\nl8\nl9")
        let layout = PhoneLayout(frame, columns: 8)
        // l4, the capture's first row, may continue a line from above: it
        // is dropped, the layout starts at l5.
        XCTAssertEqual(layout.sourceRowsAbove, 4)
        XCTAssertEqual(layout.sourceRowsBelow, 30 - (5 + 4 + 3))
        XCTAssertFalse(layout.reachesEnd)
        XCTAssertEqual(layout.sources[layout.anchor], 5)
        XCTAssertEqual(Self.text(layout.frame.rows[layout.anchor]), "l6")
        // Reaching three rows below the anchor's: within the viewport.
        XCTAssertEqual(layout.overscanBelow(reaching: layout.anchor + 3, margin: 1, current: 3, viewportRows: 4, limit: 50), 1)
        // Past the capture: more.
        XCTAssertEqual(layout.overscanBelow(reaching: layout.frame.rows.count, margin: 1, current: 3, viewportRows: 4, limit: 50), 16)

        let placement = layout.placement(ratio: 2)
        XCTAssertEqual(placement.rowsAbove, 8)
        XCTAssertEqual(placement.totalRows, 8 + layout.frame.rows.count + 36)
    }

    func testAnchoringOnARow() throws {
        let replica = try longLineReplica()
        let layout = PhoneLayout(capture(replica, above: 3, below: 4), columns: 8)
        // The long line's fifth rewrapped row ("mno") begins in source
        // row 5: the viewport goes there, and it is that row's first.
        let mno = layout.frame.rows.firstIndex { Self.text($0) == "mno" }!
        XCTAssertEqual(layout.anchor(forRow: mno, highest: 100)?.sourceRow, 5)
        XCTAssertEqual(layout.anchor(forRow: mno, highest: 100)?.sub, 0)
        // A viewport can't go below row 3: the same row, two rows below
        // the first that begins in row 3 ("ghijabcd").
        let low = layout.anchor(forRow: mno, highest: 3)
        XCTAssertEqual(low?.sourceRow, 3)
        XCTAssertEqual(low?.sub, 2)
        XCTAssertNil(layout.anchor(forRow: layout.frame.rows.count, highest: 100))
    }

    func testASliceCarriesTheCursor() throws {
        let replica = try ReplicaTerminal(cols: 20, rows: 10)
        replica.write(Data("a\r\nb\r\nc\r\n$ ".utf8))
        let layout = PhoneLayout(capture(replica), columns: 12)
        XCTAssertEqual(layout.slice(from: 2, to: 10).rows.map(Self.text), ["c", "$"])
        XCTAssertEqual(layout.slice(from: 2, to: 10).cursor?.y, 1)
        XCTAssertNil(layout.slice(from: 0, to: 2).cursor)
        // Outside the layout, or backwards: nothing, not a trap.
        XCTAssertEqual(layout.slice(from: -50, to: -40).rows.count, 0)
        XCTAssertEqual(layout.slice(from: 9, to: 3).rows.count, 0)
        XCTAssertEqual(layout.slice(from: -2, to: 1).rows.map(Self.text), ["a"])
    }
}
