import XCTest

@testable import RelativityCore

final class ClaudeTests: XCTestCase {
  func testElicitationPreservesWireValuesAndMultipleSelections() throws {
    let schema =
      #"{"type":"object","properties":{"a":{"type":"string","oneOf":[{"const":"raw","title":"Display"}]},"b":{"type":"array","items":{"anyOf":[{"const":"A"},{"const":"B"}]}},"note":{"type":"string"}}}"#
    let fields = ElicitationField.fields(
      try JSONDecoder().decode(JSONValue.self, from: Data(schema.utf8)))
    XCTAssertEqual(fields.map(\.id), ["a", "b", "note"])
    XCTAssertEqual(fields[0].choices.first?.title, "Display")
    XCTAssertEqual(fields[0].choices.first?.value, "raw")
    XCTAssertFalse(fields[0].multiple)
    XCTAssertTrue(fields[1].multiple)
    XCTAssertEqual(fields[1].choices.map(\.value), ["A", "B"])
    XCTAssertTrue(fields[2].choices.isEmpty)
  }
  func testClaudePreservesPDFAndRejectableBinaryMIME() {
    for mime in ["application/pdf", "application/zip"] {
      let data = Data("ASCII file".utf8)
      let file = PromptAttachment(filename: "测试", mimeType: mime, data: data, isImage: false)
      let blocks = HostConnection.promptBlocks(text: "", attachments: [file], harnessId: "claude")
      XCTAssertEqual(blocks.first?["resource"]?["mimeType"], .string(mime))
      XCTAssertEqual(blocks.first?["resource"]?["blob"], .string(data.base64EncodedString()))
    }
  }

  func testClaudeEffortAndMode() {
    let options = ["model", "effort", "mode"].map {
      ConfigOption(id: $0, name: $0, currentValue: "default", options: [])
    }
    let slots = ComposerConfigClassification.classify(options)
    XCTAssertEqual(slots.model?.id, "model")
    XCTAssertEqual(slots.thought?.id, "effort")
    XCTAssertEqual(slots.mode?.id, "mode")
  }
}
