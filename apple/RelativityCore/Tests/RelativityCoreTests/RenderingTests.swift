import XCTest
@testable import RelativityCore

final class RenderingTests: XCTestCase {
    func testMarkdownParserExtractsBlocks() {
        let md = """
        # Title

        Intro paragraph.

        ```swift
        let x = 1
        ```

        - Item one
        > Quote line
        """
        let blocks = MarkdownParser.parse(md)
        XCTAssertEqual(blocks.count, 5)
        if case .heading(_, let level, let text) = blocks[0] {
            XCTAssertEqual(level, 1)
            XCTAssertEqual(text, "Title")
        } else {
            XCTFail("Expected heading")
        }
        if case .codeBlock(_, let lang, let code) = blocks[2] {
            XCTAssertEqual(lang, "swift")
            XCTAssertEqual(code, "let x = 1")
        } else {
            XCTFail("Expected codeBlock")
        }
    }

    func testDiffParserTracksMultipleFilesAndLineNumbers() {
        let diff = """
        diff --git a/src/main.rs b/src/main.rs
        index 111..222 100644
        --- a/src/main.rs
        +++ b/src/main.rs
        @@ -10,3 +10,4 @@ fn main() {
         let a = 1;
        -let b = 2;
        +let b = 3;
        +let c = 4;
         println!("{}", a);
        """
        let files = DiffParser.parse(diff)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].displayPath, "src/main.rs")
        XCTAssertEqual(files[0].additionsCount, 2)
        XCTAssertEqual(files[0].deletionsCount, 1)

        let lines = files[0].hunks[0].lines
        XCTAssertEqual(lines[0].oldLineNumber, 10)
        XCTAssertEqual(lines[0].newLineNumber, 10)
        XCTAssertEqual(lines[1].kind, .deletion)
        XCTAssertEqual(lines[1].oldLineNumber, 11)
        XCTAssertNil(lines[1].newLineNumber)
        XCTAssertEqual(lines[2].kind, .addition)
        XCTAssertNil(lines[2].oldLineNumber)
        XCTAssertEqual(lines[2].newLineNumber, 11)
    }

    func testMarkdownParserParsesGFMTablesThematicBreaksAndNestedLists() {
        let md = """
        Summary line.

        | Interface | Purpose | Metric |
        | :--- | :---: | ---: |
        | `en0` | Primary LAN \\| Wi-Fi | 1500 |
        | `utun8` | Tailscale | 1280 |

        ---

        - Parent
          - Child item
        """

        let blocks = MarkdownParser.parse(md)
        XCTAssertEqual(blocks.count, 5)

        if case .table(_, let headers, let alignments, let rows) = blocks[1] {
            XCTAssertEqual(headers, ["Interface", "Purpose", "Metric"])
            XCTAssertEqual(alignments, [.leading, .center, .trailing])
            XCTAssertEqual(rows.count, 2)
            XCTAssertEqual(rows[0], ["`en0`", "Primary LAN | Wi-Fi", "1500"])
            XCTAssertEqual(rows[1], ["`utun8`", "Tailscale", "1280"])
        } else {
            XCTFail("Expected table block")
        }

        if case .thematicBreak = blocks[2] {
        } else {
            XCTFail("Expected thematicBreak block")
        }

        if case .listItem(_, let bullet, let text, let indent) = blocks[3] {
            XCTAssertEqual(bullet, "•")
            XCTAssertEqual(text, "Parent")
            XCTAssertEqual(indent, 0)
        } else {
            XCTFail("Expected parent list item")
        }

        if case .listItem(_, let bullet, let text, let indent) = blocks[4] {
            XCTAssertEqual(bullet, "•")
            XCTAssertEqual(text, "Child item")
            XCTAssertEqual(indent, 1)
        } else {
            XCTFail("Expected child list item")
        }
    }
}
