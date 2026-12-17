#if os(macOS)
  import AppKit
  import XCTest
  @testable import RelativityCore

  final class ComposerPasteTests: XCTestCase {
    @MainActor
    func testImagePasteLeavesPlainTextToEditor() async throws {
      var board = NSPasteboardItem()

      XCTAssertTrue(board.setString("普通文字", forType: .string))
      XCTAssertNil(try PromptAttachment.pastedImage(from: board))
      let bitmap = try XCTUnwrap(
        NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 2,
          pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
      for format in [NSPasteboard.PasteboardType.tiff, .png] {
        board = NSPasteboardItem()
        let bytes = try XCTUnwrap(
          bitmap.representation(using: format == .png ? .png : .tiff, properties: [:]))
        XCTAssertTrue(board.setData(bytes, forType: format))
        let image = try XCTUnwrap(PromptAttachment.pastedImage(from: board))
        XCTAssertTrue(image.isImage)
        XCTAssertEqual(image.mimeType, "image/png")
        XCTAssertEqual(NSBitmapImageRep(data: image.data)?.pixelsWide, 2)
      }
      board = NSPasteboardItem()
      XCTAssertTrue(board.setData(Data([0]), forType: .png))
      XCTAssertThrowsError(try PromptAttachment.pastedImage(from: board))
    }
  }
#endif
