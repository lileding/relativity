import XCTest

@testable import RelativityCore

final class TranscriptAttachmentTests: XCTestCase {
  func testChunkBoundaries() throws {
    var bytes = AttachmentBuffer()
    XCTAssertFalse(try bytes.append(.object(["total": .number(3), "data": .string("YWI=")])))
    XCTAssertThrowsError(try bytes.append(.object(["total": .number(4), "data": .string("Yw==")])))
    XCTAssertThrowsError(try bytes.append(.object(["total": .number(3), "data": .string("")])))
    XCTAssertTrue(try bytes.append(.object(["total": .number(3), "data": .string("Yw==")])))
    XCTAssertEqual(bytes.data, Data("abc".utf8))
    var invalid = AttachmentBuffer()
    XCTAssertThrowsError(
      try invalid.append(.object(["total": .number(20_000_000), "data": .string("QQ==")])))
    XCTAssertThrowsError(
      try invalid.append(.object(["total": .number(1), "data": .string("%%%")])))
    XCTAssertThrowsError(
      try invalid.append(.object(["total": .number(1), "data": .string("YWI=")])))
  }

  func testImageDecoder() async throws {
    let pixel = try XCTUnwrap(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      ))
    let preview = try await TranscriptImage.thumbnail(pixel)
    XCTAssertTrue(preview.hasPrefix("data:image/png;base64,"))
    do {
      _ = try await TranscriptImage.thumbnail(Data("not a picture".utf8))
      XCTFail("Text was accepted as an image")
    } catch is AttachmentError {}
  }
}
