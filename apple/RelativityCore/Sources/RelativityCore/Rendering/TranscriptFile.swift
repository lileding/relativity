#if os(macOS) || os(iOS)
  import PDFKit
  import SwiftUI
  import WebKit

  /// The lifetime of the preview owns the temporary file handed to the system share sheet.
  public final class TranscriptFile: Identifiable {
    public enum Content {
      case image(CGImage)
      case html
      case markdown(String)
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
          switch url.pathExtension.lowercased() {
          case "md", "markdown": content = .markdown(text)
          default: content = .source(text)
          }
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

  extension WKWebViewConfiguration {
    static func attachmentPreview() -> WKWebViewConfiguration {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      #if os(macOS)
        // Give overflowing documents and tables a draggable track even with overlay scrollers.
        // An isolated stylesheet also reaches the sandboxed HTML frame without modifying its source.
        let scrollbars = WKUserScript(
          source: """
            const sheet = new CSSStyleSheet()
            sheet.replaceSync(`
              ::-webkit-scrollbar { width: 10px; height: 10px; }
              ::-webkit-scrollbar-track { background: rgba(128,128,128,.1); }
              ::-webkit-scrollbar-thumb {
                background: rgba(128,128,128,.75);
                border: 2px solid transparent;
                background-clip: padding-box;
                border-radius: 10px;
                min-height: 24px;
                min-width: 24px;
              }
              ::-webkit-scrollbar-thumb:hover { background-color: #888; }
              ::-webkit-scrollbar-corner { background: transparent; }
            `)
            document.adoptedStyleSheets.push(sheet)
            """,
          injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient)
        config.userContentController.addUserScript(scrollbars)
      #endif
      return config
    }
  }

  @MainActor public struct TextAttachmentPreview {
    let content: TranscriptFile.Content
    @Environment(\.openURL) private var openURL
    let fileExtension: String
    let line: Int
    let size: CGFloat
    @Binding var failed: Bool

    public init(
      content: TranscriptFile.Content, file: TranscriptFile, size: CGFloat, failed: Binding<Bool>
    ) {
      self.content = content
      fileExtension = file.url.pathExtension.lowercased()
      line = file.line ?? 0
      self.size = size
      _failed = failed
    }

    public func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor public final class Coordinator: NSObject, WKNavigationDelegate {
      private let preview: TextAttachmentPreview
      fileprivate init(_ preview: TextAttachmentPreview) { self.preview = preview }

      public func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
      ) {
        if action.navigationType == .other, action.request.url == pageURL {
          decisionHandler(.allow)
          return
        }
        decisionHandler(.cancel)
        if action.navigationType == .linkActivated, let url = action.request.url,
          ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        {
          preview.openURL(url)
        }
      }

      fileprivate var pageURL: URL?

      public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
          do {
            let script: String
            let text: String
            switch preview.content {
            case .markdown(let body):
              script = "showMarkdown(text, size, phone)"
              text = body
            case .source(let source):
              script = "showSource(text, ext, line, size)"
              text = source
            default:
              preview.failed = true
              return
            }
            var arguments: [String: Any] = [
              "text": text, "ext": preview.fileExtension, "line": preview.line,
              "size": Double(preview.size), "phone": false,
            ]
            #if os(iOS)
              arguments["phone"] = webView.traitCollection.userInterfaceIdiom == .phone
            #endif
            let _: Any? = try await webView.callAsyncJavaScript(
              script, arguments: arguments, in: nil, contentWorld: .page)
            #if os(macOS)
              if let window = webView.window, window.firstResponder === window {
                window.makeFirstResponder(webView)
              }
            #endif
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

    func makeWebView(_ coordinator: Coordinator) -> WKWebView {
      let config = WKWebViewConfiguration.attachmentPreview()
      let web = WKWebView(frame: .zero, configuration: config)
      web.navigationDelegate = coordinator
      if let url = Bundle.module.url(
        forResource: "source", withExtension: "html", subdirectory: "Transcript")
      {
        coordinator.pageURL = url
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
      } else {
        Task { failed = true }
      }
      return web
    }
  }

  #if os(macOS)
    extension TextAttachmentPreview: NSViewRepresentable {
      public func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
      public func updateNSView(_ view: WKWebView, context: Context) {}
    }
  #else
    extension TextAttachmentPreview: UIViewRepresentable {
      public func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
      public func updateUIView(_ view: WKWebView, context: Context) {}
    }
  #endif
#endif
