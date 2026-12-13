import XCTest

/// Typing through a real input method: the on-screen pinyin keyboard,
/// tapped as a person would — its letters compose, its candidates commit.
/// (XCTest's typeText and typeKey insert text past input methods, so only
/// taps on the keyboard reach one.)
///
/// Run by scripts/ios-e2e.ts against the app it has paired: it leaves
/// "open PIGEON_TAB" in the app's automation inbox, which the app runs
/// when this test launches it. PIGEON_DRIVER is the dev instance's driver
/// (the simulator reaches the Mac's localhost), which says what the
/// Mac's shell got. PIGEON_MARKER starts the line (new each run: zsh
/// would suggest an old run's line after a repeated prefix, and the
/// suggestion reads back as part of the line). The simulator has the Simplified Chinese pinyin
/// keyboard after English (Settings → General → Keyboard → Keyboards).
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

        // The globe key to the pinyin keyboard.
        switchKeyboard(app, keyboard, returnKey: "换行")

        tap(keyboard, "nihao")
        sleep(1)
        XCTAssertEqual(try macLine(), before, "composing must send nothing to the Mac")
        // The ios-e2e script looks at the phone meanwhile (the composition drawn).
        sleep(2)
        try candidate(app, "你好").tap()
        let committed = try waitForMacLine { $0.contains("你好") }
        XCTAssertFalse(committed.contains("nihao") || committed.contains("ni hao"), "pinyin reached the Mac: \(committed)")
        XCTAssertEqual(committed.components(separatedBy: "你好").count, 2, "committed more than once: \(committed)")

        // Delete in the middle of a composition edits the composition.
        tap(keyboard, "shij")
        keyboard.keys["delete"].tap()
        sleep(1)
        XCTAssertEqual(try macLine(), committed, "a delete while composing reached the Mac")
        tap(keyboard, "jie")
        try candidate(app, "世界").tap()
        let second = try waitForMacLine { $0.contains("你好世界") }
        XCTAssertFalse(second.contains("shi"), "pinyin reached the Mac: \(second)")

        // Back to English, where nothing composes: its Return is the terminal's.
        switchKeyboard(app, keyboard, returnKey: "return")
        keyboard.buttons["Return"].tap()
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

    private func tap(_ keyboard: XCUIElement, _ letters: String) {
        for letter in letters { keyboard.keys[String(letter)].tap() }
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
