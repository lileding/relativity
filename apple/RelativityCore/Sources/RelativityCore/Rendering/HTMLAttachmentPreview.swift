#if os(macOS) || os(iOS)
  import SwiftUI
  import WebKit

  /// One disposable WebView per attachment. No transcript handlers or file access.
  @MainActor public struct HTMLAttachmentPreview {
    private let data: Data

    public init(data: Data) {
      self.data = data
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor public final class Coordinator: NSObject, WKNavigationDelegate {
      public func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
      ) {
        guard let frame = action.targetFrame else {
          decisionHandler(.cancel)
          return
        }
        let expected = frame.isMainFrame ? "about:blank" : "about:srcdoc"
        decisionHandler(action.request.url?.absoluteString == expected ? .allow : .cancel)
      }
    }

    func makeWebView(_ coordinator: Coordinator) -> WKWebView {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      config.preferences.javaScriptCanOpenWindowsAutomatically = false
      let web = WKWebView(frame: .zero, configuration: config)
      web.navigationDelegate = coordinator

      // srcdoc inherits the parent policy. The sandbox gives the attachment an opaque origin.
      let source = String(decoding: data, as: UTF8.self)
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "<", with: "&lt;")
      let page = """
        <!doctype html><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none';
          script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:;
          font-src data:; media-src data: blob:; base-uri 'none'; form-action 'none'">
        <style>body{margin:0}iframe{display:block;border:0;width:100vw;height:100dvh}</style>
        <iframe sandbox="allow-scripts" referrerpolicy="no-referrer" srcdoc="\(source)"></iframe>
        """
      web.loadHTMLString(page, baseURL: nil)
      return web
    }
  }

  #if os(macOS)
    extension HTMLAttachmentPreview: NSViewRepresentable {
      public func makeNSView(context: Context) -> WKWebView {
        makeWebView(context.coordinator)
      }

      public func updateNSView(_ web: WKWebView, context: Context) {}
    }
  #else
    extension HTMLAttachmentPreview: UIViewRepresentable {
      public func makeUIView(context: Context) -> WKWebView {
        makeWebView(context.coordinator)
      }

      public func updateUIView(_ web: WKWebView, context: Context) {}
    }
  #endif
#endif
