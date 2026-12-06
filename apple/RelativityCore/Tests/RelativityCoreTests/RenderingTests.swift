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
}
