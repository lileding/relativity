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
  import ImageIO
  import UIKit
  import UniformTypeIdentifiers

  extension PromptAttachment {
    /// Return nil for text so UIKit can replace the selection and preserve undo.
    @MainActor
    public static func pastedAttachment(from provider: NSItemProvider) async throws
      -> PromptAttachment?
    {
      let types = provider.registeredContentTypes
      var images = types.filter { $0.conforms(to: .image) }
      // Screenshots can offer HEIC first. Use the system PNG without re-encoding it.
      if let png = images.firstIndex(of: .png) {
        images.swapAt(0, png)
      }
      if types.contains(.fileURL) {
        do {
          return try await pastedFile(from: provider)
        } catch {
          // A temporary URL can expire while the image representation is still available.
          guard !images.isEmpty else { throw error }
        }
      }

      for (index, image) in images.enumerated() {
        do {
          let bytes = try await provider.pasteData(for: image)
          return try await pastedImage(bytes, name: provider.suggestedName)
        } catch {
          guard index + 1 < images.count else { throw error }
        }
      }

      if provider.preferredPresentationStyle != .attachment,
        types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) })
      {
        return nil
      }
      guard let type = types.first(where: { $0.conforms(to: .data) && !$0.isDynamic })
      else { return nil }
      let bytes = try await provider.pasteData(for: type)
      return pastedData(bytes, type: type, name: provider.suggestedName)
    }

    private static func pastedImage(_ bytes: Data, name: String?) async throws -> PromptAttachment {
      guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
        let identifier = CGImageSourceGetType(source),
        let detected = UTType(identifier as String), detected.conforms(to: .image)
      else { throw CocoaError(.fileReadCorruptFile) }
      let stem = (name as NSString?)?.deletingPathExtension
      if detected == .heic || detected == .heif {
        guard let png = UIImage(data: bytes)?.pngData() else {
          throw CocoaError(.fileReadCorruptFile)
        }
        return pastedData(png, type: .png, name: stem.map { $0 + ".png" })
      }
      let suffix = (name as NSString?)?.pathExtension ?? ""
      if !suffix.isEmpty, UTType(filenameExtension: suffix) != detected,
        let ext = detected.preferredFilenameExtension
      {
        return pastedData(bytes, type: detected, name: stem.map { $0 + "." + ext })
      }
      return pastedData(bytes, type: detected, name: name)
    }

    @MainActor
    private static func pastedFile(from provider: NSItemProvider) async throws -> PromptAttachment {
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

    private static func pastedData(_ bytes: Data, type: UTType, name suggestedName: String?)
      -> PromptAttachment
    {
      var name = (suggestedName as NSString?)?.lastPathComponent ?? ""
      if name.isEmpty { name = "paste-\(UUID().uuidString)" }
      if (name as NSString).pathExtension.isEmpty, let suffix = type.preferredFilenameExtension {
        name += ".\(suffix)"
      }
      return PromptAttachment(
        filename: name, mimeType: type.preferredMIMEType ?? "application/octet-stream",
        data: bytes, isImage: type.conforms(to: .image))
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
