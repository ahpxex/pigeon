import PigeonText
import XCTest

final class PigeonTextTests: XCTestCase {
    func testMarkdownBlocks() {
        let blocks = MarkdownBlock.parse("""
            # Plan: hello
            Intro line one
            continues here.

            ## Steps
            1. Create `hello.txt`
               with **Green**
            2) Print it
              - nested
            * bullet

            ```sh
            cat hello.txt
            # not a heading
            ```
            > quoted
            > more
            | a | b |
            |---|---|
            ---
            #hashtag stays text
            """)
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Plan: hello"),
            .paragraph("Intro line one continues here."),
            .heading(level: 2, text: "Steps"),
            .listItem(depth: 0, marker: "1.", text: "Create `hello.txt` with **Green**"),
            .listItem(depth: 0, marker: "2.", text: "Print it"),
            .listItem(depth: 1, marker: "•", text: "nested"),
            .listItem(depth: 0, marker: "•", text: "bullet"),
            .code("cat hello.txt\n# not a heading"),
            .quote("quoted more"),
            .table("| a | b |\n|---|---|"),
            .rule,
            .paragraph("#hashtag stays text"),
        ])
        XCTAssertEqual(MarkdownBlock.parse("```\nunclosed\nfence"), [.code("unclosed\nfence")])
    }

    func testVisibleText() {
        XCTAssertEqual(VisibleText.visible("a\u{1B}[2Jb\n\tc"), "a\\u{001B}[2Jb\n\tc")
        // Bidi overrides and line separators can't reorder or add lines.
        XCTAssertEqual(VisibleText.visible("rm notes\u{202E}txt.exe"), "rm notes\\u{202E}txt.exe")
        XCTAssertEqual(VisibleText.visible("x\u{2028}y"), "x\\u{2028}y")
        XCTAssertEqual(VisibleText.oneLine("  one\ntwo\tthree  "), "one ⏎ two three")
    }
}
