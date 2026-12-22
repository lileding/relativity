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

#if os(iOS)
  import UIKit
  import UniformTypeIdentifiers

  extension PromptAttachment {
    /// Return nil for text so UIKit can replace the selection and preserve undo.
    @MainActor
    public static func pastedAttachment(from provider: NSItemProvider) async throws
      -> PromptAttachment?
    {
      let types = provider.registeredContentTypes
      if types.contains(.fileURL) {
        let url: URL = try await withCheckedThrowingContinuation { continuation in
          provider.loadObject(ofClass: NSURL.self) { object, error in
            if let url = object as? URL, url.isFileURL {
              continuation.resume(returning: url)
            } else {
              continuation.resume(throwing: error ?? CocoaError(.fileReadInvalidFileName))
            }
          }
        }
        return try await Task.detached(priority: .userInitiated) {
          let accessed = url.startAccessingSecurityScopedResource()
          defer { if accessed { url.stopAccessingSecurityScopedResource() } }
          let type = UTType(filenameExtension: url.pathExtension) ?? .data
          return PromptAttachment(
            filename: url.lastPathComponent,
            mimeType: type.preferredMIMEType ?? "application/octet-stream",
            data: try Data(contentsOf: url), isImage: type.conforms(to: .image))
        }.value
      }

      let image = types.first { $0.conforms(to: .image) }
      if image == nil, provider.preferredPresentationStyle != .attachment,
        types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) })
      {
        return nil
      }
      guard let type = image ?? types.first(where: { $0.conforms(to: .data) && !$0.isDynamic })
      else {
        return nil
      }
      let bytes = try await provider.pasteData(for: type)
      var name = (provider.suggestedName as NSString?)?.lastPathComponent ?? ""
      if name.isEmpty { name = "paste-\(UUID().uuidString)" }
      if (name as NSString).pathExtension.isEmpty, let suffix = type.preferredFilenameExtension {
        name += ".\(suffix)"
      }
      return PromptAttachment(
        filename: name, mimeType: type.preferredMIMEType ?? "application/octet-stream",
        data: bytes, isImage: image != nil)
    }
  }

  extension NSItemProvider {
    @MainActor fileprivate func pasteData(for type: UTType) async throws -> Data {
      try await withCheckedThrowingContinuation { continuation in
        loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
          if let data {
            continuation.resume(returning: data)
          } else {
            continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
          }
        }
      }
    }
  }
#endif
