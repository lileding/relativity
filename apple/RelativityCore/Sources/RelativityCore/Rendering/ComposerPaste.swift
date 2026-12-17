#if os(macOS)
  import AppKit

  extension PromptAttachment {
    @MainActor
    public static func pastedImage(from board: NSPasteboardItem) throws -> PromptAttachment? {
      let original = board.data(forType: .png)
      guard let bytes = original ?? board.data(forType: .tiff) else { return nil }
      guard let bitmap = NSBitmapImageRep(data: bytes),
        let png = original ?? bitmap.representation(using: .png, properties: [:])
      else { throw CocoaError(.fileReadCorruptFile) }
      return PromptAttachment(
        filename: "paste-\(UUID().uuidString).png", mimeType: "image/png", data: png, isImage: true)
    }
  }
#endif
