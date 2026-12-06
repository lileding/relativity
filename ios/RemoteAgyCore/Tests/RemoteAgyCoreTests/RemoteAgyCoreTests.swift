import XCTest
@testable import RemoteAgyCore

final class RemoteAgyCoreTests: XCTestCase {
    func testPairingPayloadParsing() {
        let valid = "remoteagy://pair?url=http://100.64.1.12:8787&token=abc123"
        let parsed = PairingPayload.parse(from: valid)
        XCTAssertEqual(parsed?.serverURL, "http://100.64.1.12:8787")
        XCTAssertEqual(parsed?.token, "abc123")

        XCTAssertNil(PairingPayload.parse(from: "https://example.com"))
        XCTAssertNil(PairingPayload.parse(from: "remoteagy://pair?url=http://localhost:8787"))
    }

    func testServerEventDecodingAndStoreUpdate() async throws {
        let json = """
        {
          "seq": 42,
          "timestamp": "2026-11-26T15:00:00Z",
          "event": {
            "type": "approvalRequested",
            "approval": {
              "id": "appr-1",
              "conversationId": "conv-1",
              "stepIdx": 7,
              "toolCallId": "tc-1",
              "toolName": "run_command",
              "toolArgs": { "CommandLine": "cargo test" },
              "cwd": "/Users/test/repo",
              "createdAt": "2026-11-26T15:00:00Z",
              "expiresAt": "2026-11-26T15:00:50Z",
              "status": "pending"
            }
          }
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let event = try JSONDecoder().decode(SequencedEvent.self, from: data)
        XCTAssertEqual(event.seq, 42)

        await MainActor.run {
            let store = RemoteAgyStore()
            store.apply(event)
            XCTAssertEqual(store.pendingApprovals.count, 1)
            XCTAssertEqual(store.pendingApprovals.first?.toolName, "run_command")
            XCTAssertEqual(store.pendingApprovals.first?.toolArgs.singleLineSummary, "cargo test")
        }
    }

    func testMarkdownParserBlocks() {
        let md = """
        # 诊断结果
        检查如下：

        - 第一项
        1. 有序项

        ```swift
        print("hello")
        ```
        """
        let blocks = MarkdownParser.parse(md)
        XCTAssertEqual(blocks.count, 5)
        if case .heading(_, let level, let text) = blocks[0] {
            XCTAssertEqual(level, 1)
            XCTAssertEqual(text, "诊断结果")
        } else {
            XCTFail("Expected heading")
        }
        if case .codeBlock(_, let lang, let code) = blocks[4] {
            XCTAssertEqual(lang, "swift")
            XCTAssertEqual(code, "print(\"hello\")")
        } else {
            XCTFail("Expected codeBlock")
        }
    }
}
