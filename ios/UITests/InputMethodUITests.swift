import XCTest

/// Typing through the on-screen keyboard, tapped as a person would: the
/// English keyboard's own conveniences (a period for a double space,
/// curly quotes, dashes) stay off, and the pinyin keyboard composes on
/// the phone, commits with a candidate or the space bar, and its Return
/// runs the line. (XCTest's typeText and typeKey insert text past input
/// methods, so only taps on the keyboard reach one.)
///
/// Run by scripts/ios-e2e.ts against the app it has paired: it leaves
/// "open PIGEON_TAB" in the app's automation inbox, which the app runs
/// when this test launches it. PIGEON_DRIVER is the dev instance's driver
/// (the simulator reaches the Mac's localhost), which says what the
/// Mac's shell got. PIGEON_MARKER starts the line (new each run: zsh
/// would suggest an old run's line after a repeated prefix, and the
/// suggestion reads back as part of the line). The simulator has the
/// Simplified Chinese pinyin keyboard after English (Settings → General →
/// Keyboard → Keyboards).
final class InputMethodUITests: XCTestCase {
    private var tab = ""
    private var driver = ""
    private var marker = ""

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let tab = environment["PIGEON_TAB"], let driver = environment["PIGEON_DRIVER"] else {
            throw XCTSkip("needs PIGEON_TAB and PIGEON_DRIVER (scripts/ios-e2e.ts)")
        }
        self.tab = tab
        self.driver = driver
        marker = environment["PIGEON_MARKER"] ?? "ime-\(UInt32.random(in: 0...UInt32.max))-"
        continueAfterFailure = false
    }

    func testPinyinComposesOnThePhoneAndCommitsOnce() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-PigeonAutomation", "YES"]
        app.launch()
        let terminal = app.descendants(matching: .any)["terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 20), "the tab never opened")
        sleep(2)  // Its first frames.
        terminal.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "no keyboard")

        // Something before the composition, so the line ends up a command
        // the shell runs.
        app.typeText("echo \(marker)")
        let before = try waitForMacLine { $0.hasSuffix(marker) }

        // The software keyboard's own conveniences stay off: a double
        // space is not a period, quotes are straight, two hyphens are not
        // a dash. Then its delete key takes it all back.
        switchKeyboard(app, keyboard, returnKey: "return")
        press(keyboard, ["a", "space", "space", "b", "\"", "'", "-", "-"])
        let typed = try waitForMacLine { $0.hasSuffix("a  b\"'--") }
        XCTAssertTrue(typed.hasSuffix(marker + "a  b\"'--"), "the keyboard changed what was typed: \(typed)")
        press(keyboard, Array(repeating: "delete", count: 8))
        XCTAssertEqual(try waitForMacLine { $0 == before }, before)

        // The globe key to the pinyin keyboard.
        switchKeyboard(app, keyboard, returnKey: "换行")

        press(keyboard, ["n", "i", "h", "a", "o"])
        sleep(1)
        XCTAssertEqual(try macLine(), before, "composing must send nothing to the Mac")
        // The ios-e2e script looks at the phone meanwhile (the composition drawn).
        sleep(2)
        try candidate(app, "你好").tap()
        let committed = try waitForMacLine { $0.contains("你好") }
        XCTAssertFalse(committed.contains("nihao") || committed.contains("ni hao"), "pinyin reached the Mac: \(committed)")
        XCTAssertEqual(committed.components(separatedBy: "你好").count, 2, "committed more than once: \(committed)")

        // Delete in the middle of a composition edits the composition; the
        // space bar (选定) commits the first candidate.
        press(keyboard, ["s", "h", "i", "j", "delete"])
        sleep(1)
        XCTAssertEqual(try macLine(), committed, "a delete while composing reached the Mac")
        press(keyboard, ["j", "i", "e"])
        XCTAssertEqual(keyboard.keys["space"].label, "选定", "the space bar doesn't pick a candidate")
        press(keyboard, ["space"])
        let second = try waitForMacLine { $0.contains("你好世界") }
        XCTAssertTrue(second.hasSuffix(marker + "你好世界"), "not just the candidate: \(second)")

        // Nothing composed: the pinyin keyboard's Return (换行) is the
        // terminal's, and the shell runs the line.
        keyboard.buttons["Return"].tap()
        let ran = try waitForMacScreen { $0.contains(marker + "你好世界") && $0.components(separatedBy: "\n").contains(marker + "你好世界") }
        XCTAssertTrue(ran.components(separatedBy: "\n").contains(marker + "你好世界"))

        // Leave the simulator on English, as it was.
        switchKeyboard(app, keyboard, returnKey: "return")
    }

    /// The globe ("Next keyboard", whose value names the keyboard it goes
    /// to) until the keyboard is the one wanted: the pinyin keyboard's
    /// Return says 换行, English's says return.
    private func switchKeyboard(_ app: XCUIApplication, _ keyboard: XCUIElement, returnKey: String) {
        let globe = app.buttons["Next keyboard"]
        XCTAssertTrue(globe.waitForExistence(timeout: 5), "no globe key")
        for _ in 0..<3 where keyboard.buttons["Return"].label != returnKey {
            globe.tap()
            sleep(1)
        }
        XCTAssertEqual(keyboard.buttons["Return"].label, returnKey, "not on the wanted keyboard")
    }

    /// Taps keys by name ("space", "delete" or what a key shows), turning
    /// to the keyboard's other layer (letters, numbers) for one not shown.
    private func press(_ keyboard: XCUIElement, _ keys: [String]) {
        for name in keys {
            let key = keyboard.keys[name]
            if !key.exists { keyboard.keys["more"].tap() }
            XCTAssertTrue(key.waitForExistence(timeout: 2), "no key \(name)")
            key.tap()
        }
    }

    /// A candidate in the keyboard's bar (cells named by their text).
    private func candidate(_ app: XCUIApplication, _ text: String) throws -> XCUIElement {
        let cell = app.cells[text]
        XCTAssertTrue(cell.waitForExistence(timeout: 5), "no candidate \(text)")
        return cell
    }

    // MARK: The Mac's side

    /// The line the cursor is on in the tab's viewport (the shell's input).
    private func macLine() throws -> String {
        let url = URL(string: "\(driver)/text?viewport=1&id=\(tab)")!
        var result: Result<String, Error> = .success("")
        let done = expectation(description: "driver")
        URLSession.shared.dataTask(with: url) { data, _, error in
            if let error { result = .failure(error) } else { result = .success(String(decoding: data ?? Data(), as: UTF8.self)) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        let lines = try result.get().split(separator: "\n").map { String($0) }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return lines.last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    private func macScreen() throws -> String {
        let url = URL(string: "\(driver)/text?id=\(tab)")!
        var result: Result<String, Error> = .success("")
        let done = expectation(description: "driver")
        URLSession.shared.dataTask(with: url) { data, _, error in
            if let error { result = .failure(error) } else { result = .success(String(decoding: data ?? Data(), as: UTF8.self)) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return try result.get().split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }

    private func waitForMacScreen(_ condition: (String) -> Bool) throws -> String {
        var screen = ""
        for _ in 0..<50 {
            screen = try macScreen()
            if condition(screen) { return screen }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the Mac's screen never matched: \(screen.suffix(400))")
        return screen
    }

    private func waitForMacLine(_ condition: (String) -> Bool) throws -> String {
        var line = ""
        for _ in 0..<50 {
            line = try macLine()
            if condition(line) { return line }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the Mac's line never matched: \(line)")
        return line
    }
}
