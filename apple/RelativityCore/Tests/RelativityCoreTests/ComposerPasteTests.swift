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

#if os(iOS)
  import UIKit
  import UniformTypeIdentifiers
  import XCTest
  @testable import RelativityCore

  @MainActor
  final class ComposerPasteTests: XCTestCase {
    func testTextAndWebLinksStayInTheEditor() async throws {
      for provider in [
        NSItemProvider(object: "代码\nlet a = 42" as NSString),
        NSItemProvider(object: try XCTUnwrap(NSURL(string: "https://example.com"))),
      ] {
        let attachment = try await PromptAttachment.pastedAttachment(from: provider)
        XCTAssertNil(attachment)
      }
    }

    func testPastedScreenshotIsAnImage() async throws {
      let image = UIGraphicsImageRenderer(size: CGSize(width: 3, height: 2)).image { context in
        context.fill(CGRect(x: 0, y: 0, width: 3, height: 2))
      }
      let result = try await PromptAttachment.pastedAttachment(from: NSItemProvider(object: image))
      let attachment = try XCTUnwrap(result)
      XCTAssertTrue(attachment.isImage)
      XCTAssertNotNil(UIImage(data: attachment.data))
      XCTAssertTrue(attachment.mimeType.hasPrefix("image/"))
    }

    func testScreenshotSurvivesDeletedFileAndRepeatPaste() async throws {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
      let provider = NSItemProvider(object: url as NSURL)
      let png = UIGraphicsImageRenderer(size: CGSize(width: 3, height: 2)).pngData { context in
        context.fill(CGRect(x: 0, y: 0, width: 3, height: 2))
      }
      provider.registerDataRepresentation(
        forTypeIdentifier: UTType.png.identifier, visibility: .all
      ) {
        finish in
        finish(png, nil)
        return nil
      }
      for _ in 0..<2 {
        let result = try await PromptAttachment.pastedAttachment(from: provider)
        let image = try XCTUnwrap(result)
        XCTAssertTrue(image.isImage)
        XCTAssertEqual(image.mimeType, "image/png")
        XCTAssertEqual(image.data, png)
      }
    }

    func testGenericImageGetsConcreteType() async throws {
      let png = UIGraphicsImageRenderer(size: CGSize(width: 3, height: 2)).pngData { context in
        context.fill(CGRect(x: 0, y: 0, width: 3, height: 2))
      }
      let provider = NSItemProvider(item: png as NSData, typeIdentifier: UTType.image.identifier)
      let result = try await PromptAttachment.pastedAttachment(from: provider)
      let image = try XCTUnwrap(result)
      XCTAssertEqual(image.mimeType, "image/png")
      XCTAssertTrue(image.filename.hasSuffix(".png"))
      XCTAssertEqual(image.data, png)
    }

    func testHEICScreenshotBecomesPortablePNG() async throws {
      let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 120)).image { context in
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 120))
      }
      let heic = try XCTUnwrap(image.heicData())
      let provider = NSItemProvider(item: heic as NSData, typeIdentifier: UTType.heic.identifier)
      provider.suggestedName = "Screenshot.heic"
      let result = try await PromptAttachment.pastedAttachment(from: provider)
      let file = try XCTUnwrap(result)
      XCTAssertEqual(file.filename, "Screenshot.png")
      XCTAssertEqual(file.mimeType, "image/png")
      XCTAssertTrue(file.data.starts(with: [0x89, 0x50, 0x4e, 0x47]))
      XCTAssertEqual(UIImage(data: file.data)?.cgImage?.width, image.cgImage?.width)
    }

    func testInvalidPNGUsesNextImageRepresentation() async throws {
      let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 12)).image { context in
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 12))
      }
      let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 1))
      let provider = NSItemProvider(
        item: Data([0]) as NSData, typeIdentifier: UTType.png.identifier)
      provider.suggestedName = "Screenshot.png"
      provider.registerDataRepresentation(
        forTypeIdentifier: UTType.jpeg.identifier, visibility: .all
      ) {
        finish in
        finish(jpeg, nil)
        return nil
      }
      let result = try await PromptAttachment.pastedAttachment(from: provider)
      let file = try XCTUnwrap(result)
      XCTAssertEqual(file.mimeType, "image/jpeg")
      XCTAssertEqual((file.filename as NSString).deletingPathExtension, "Screenshot")
      XCTAssertEqual(UTType(filenameExtension: (file.filename as NSString).pathExtension), .jpeg)
      XCTAssertEqual(file.data, jpeg)
    }

    func testPDFKeepsItsNameAndBytes() async throws {
      let data = Data("%PDF-1.7".utf8)
      let provider = NSItemProvider(item: data as NSData, typeIdentifier: UTType.pdf.identifier)
      provider.suggestedName = "报告.pdf"
      let result = try await PromptAttachment.pastedAttachment(from: provider)
      let file = try XCTUnwrap(result)
      XCTAssertEqual(file.filename, "报告.pdf")
      XCTAssertEqual(file.mimeType, "application/pdf")
      XCTAssertEqual(file.data, data)
      XCTAssertFalse(file.isImage)
    }

    func testTextFileOfferedAsAttachmentStaysAFile() async throws {
      let data = Data("# 设计".utf8)
      let provider = NSItemProvider(
        item: data as NSData, typeIdentifier: UTType.utf8PlainText.identifier)
      provider.suggestedName = "设计.txt"
      provider.preferredPresentationStyle = .attachment
      let result = try await PromptAttachment.pastedAttachment(from: provider)
      let file = try XCTUnwrap(result)
      XCTAssertEqual(file.filename, "设计.txt")
      XCTAssertEqual(file.data, data)
    }

    func testFileURLIsNotInsertedAsText() async throws {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
      let data = Data("中文文件".utf8)
      try data.write(to: url)
      addTeardownBlock { try FileManager.default.removeItem(at: url) }
      let provider = NSItemProvider(object: url as NSURL)
      let result = try await PromptAttachment.pastedAttachment(from: provider)
      let file = try XCTUnwrap(result)
      XCTAssertEqual(file.filename, url.lastPathComponent)
      XCTAssertEqual(file.data, data)
    }
  }
#endif
