#if os(macOS) || os(iOS)
  import PDFKit
  import SwiftUI
  import WebKit

  /// The lifetime of the preview owns the temporary file handed to the system share sheet.
  public final class TranscriptFile: Identifiable {
    public enum Content {
      case image(CGImage)
      case html
      case pdf(PDFDocument)
      case source(String)
      case unavailable
    }

    public let url: URL
    public let data: Data
    public let line: Int?
    public let content: Content
    public var name: String { url.lastPathComponent }

    public init(path: String, data: Data, line: Int? = nil) async throws {
      let name = (path as NSString).lastPathComponent
      guard !name.isEmpty, name != ".", name != "..", name != "/" else {
        throw CocoaError(.fileWriteInvalidFileName)
      }
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
      url = directory.appendingPathComponent(name, isDirectory: false)
      self.data = data
      self.line = line
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      do {
        try data.write(to: url, options: .withoutOverwriting)
      } catch {
        Self.removeDirectory(directory)
        throw error
      }
      switch url.pathExtension.lowercased() {
      case "html", "htm":
        content = .html
      case "pdf":
        if let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 {
          content = .pdf(pdf)
        } else {
          content = .unavailable
        }
      case "png", "jpg", "jpeg", "webp", "gif":
        do {
          content = .image(try await TranscriptImage.decode(data, maxPixels: 4096))
        } catch {
          // Decoding is optional. The original bytes remain available for sharing and saving.
          content = .unavailable
        }
      default:
        if data.count <= 2 * 1024 * 1024, !data.contains(0),
          let text = String(data: data, encoding: .utf8)
        {
          content = .source(text)
        } else {
          content = .unavailable
        }
      }
    }

    deinit { Self.removeDirectory(url.deletingLastPathComponent()) }

    private static func removeDirectory(_ directory: URL) {
      do {
        try FileManager.default.removeItem(at: directory)
      } catch {
        NSLog("Failed to remove temporary attachment: %@", error.localizedDescription)
      }
    }
  }

  @MainActor public struct SourceAttachmentPreview {
    let text: String
    let fileExtension: String
    let line: Int
    let size: CGFloat
    @Binding var failed: Bool

    public init(text: String, file: TranscriptFile, size: CGFloat, failed: Binding<Bool>) {
      self.text = text
      fileExtension = file.url.pathExtension.lowercased()
      line = file.line ?? 0
      self.size = size
      _failed = failed
    }

    public func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor public final class Coordinator: NSObject, WKNavigationDelegate {
      private let preview: SourceAttachmentPreview
      fileprivate init(_ preview: SourceAttachmentPreview) { self.preview = preview }

      public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
          do {
            let _: Any? = try await webView.callAsyncJavaScript(
              "showSource(text, ext, line, size)",
              arguments: [
                "text": preview.text, "ext": preview.fileExtension, "line": preview.line,
                "size": Double(preview.size),
              ], in: nil, contentWorld: .page)
          } catch {
            preview.failed = true
          }
        }
      }

      public func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
      ) {
        preview.failed = true
      }
    }

    private func makeWebView(_ coordinator: Coordinator) -> WKWebView {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      let web = WKWebView(frame: .zero, configuration: config)
      web.navigationDelegate = coordinator
      if let url = Bundle.module.url(
        forResource: "source", withExtension: "html", subdirectory: "Transcript")
      {
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
      } else {
        Task { failed = true }
      }
      return web
    }
  }

  #if os(macOS)
    extension SourceAttachmentPreview: NSViewRepresentable {
      public func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
      public func updateNSView(_ view: WKWebView, context: Context) {}
    }
  #else
    extension SourceAttachmentPreview: UIViewRepresentable {
      public func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
      public func updateUIView(_ view: WKWebView, context: Context) {}
    }
  #endif
#endif
