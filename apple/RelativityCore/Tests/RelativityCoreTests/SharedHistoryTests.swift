import XCTest

@testable import RelativityCore

final class SharedHistoryTests: XCTestCase {
  func testReplacementNeverDuplicatesCachedHistory() throws {
    let message: JSONValue = .object([
      "sessionUpdate": .string("agent_message_chunk"),
      "content": .object(["text": .string("from CLI")]),
    ])
    let snapshot = try XCTUnwrap(
      SessionUpdateEnvelope.parse(
        from: .object([
          "sessionId": .string("s"),
          "update": .object([
            "sessionUpdate": .string("history_replace"), "items": .array([message]),
          ]),
        ])))
    var items = [TimelineItem(role: .user, text: "stale")]
    for _ in 0..<2 {
      TimelineReducer.apply(snapshot, to: &items, lastAppliedSeq: 3)
      XCTAssertEqual(items.map(\.text), ["from CLI"])
    }
  }
}
