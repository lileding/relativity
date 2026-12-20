#if os(macOS) || os(iOS)
  import SwiftUI
  import WebKit

  #if os(iOS)
    /// A window may keep one unused local page. Never recycle a page containing session data.
    @MainActor @Observable public final class TranscriptPreloader: NSObject, WKNavigationDelegate {
      @ObservationIgnored private var page: WKWebView?
      @ObservationIgnored private var ready = false

      public func prepare() {
        guard page == nil, let url = TranscriptResources.page else { return }
        let view = TranscriptWebView.newPage()
        page = view
        view.navigationDelegate = self
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
      }

      public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === page { ready = true }
      }

      public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === page {
          page = nil
          ready = false
        }
      }

      fileprivate func take() -> WKWebView? {
        defer {
          page = nil
          ready = false
        }
        return ready ? page : nil
      }
    }
  #endif

  /// The parent keys this view by ScopedSessionID. A detached page cannot send actions.
  @MainActor public struct TranscriptWebView {
    @Environment(\.colorScheme) private var scheme
    #if os(iOS)
      @Environment(TranscriptPreloader.self) private var preloader: TranscriptPreloader?
    #endif
    let entries: [ConversationTimelineEntry]
    let scale: CGFloat
    let online: Bool
    let state: SessionRunState
    let jump: Int
    let hasOlder: Bool
    let hasNewer: Bool
    let topInset: CGFloat
    let bottomInset: CGFloat
    let initialPosition: (String, Double)?
    let attachment: (@MainActor (String, String) async throws -> Data)?
    let onAction: (Action) -> Void

    public enum Action {
      case pinned(Bool)
      case position(String, Double)
      case older
      case newer
      case detail(String)
      case copy(String)
      case link(URL)
      case file(String)
      case preview(String, String)
      case download(String, String)
      case diff
      case question(AskQuestionPrompt)
      case error(String)
    }

    public init(
      entries: [ConversationTimelineEntry], scale: CGFloat, online: Bool,
      state: SessionRunState, jump: Int, hasOlder: Bool = false, hasNewer: Bool = false,
      topInset: CGFloat = 0, bottomInset: CGFloat = 0,
      initialPosition: (String, Double)? = nil,
      attachment: (@MainActor (String, String) async throws -> Data)? = nil,
      onAction: @escaping (Action) -> Void
    ) {
      self.entries = entries
      self.scale = scale
      self.online = online
      self.state = state
      self.jump = jump
      self.hasOlder = hasOlder
      self.hasNewer = hasNewer
      self.topInset = topInset
      self.bottomInset = bottomInset
      self.initialPosition = initialPosition
      self.attachment = attachment
      self.onAction = onAction
    }

    public func makeCoordinator() -> TranscriptBridge { TranscriptBridge(self) }

    fileprivate static func newPage() -> WKWebView {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      let view = WKWebView(frame: .zero, configuration: config)
      return view
    }

    private func makeWebView(_ coordinator: TranscriptBridge) -> WKWebView {
      #if os(iOS)
        if let prepared = preloader?.take() {
          mount(prepared, coordinator: coordinator)
          return prepared
        }
      #endif
      let view = Self.newPage()
      mount(view, coordinator: coordinator)
      return view
    }

    func mount(_ view: WKWebView, coordinator: TranscriptBridge) {
      view.configuration.userContentController.add(coordinator, name: "transcript")
      view.configuration.userContentController.addScriptMessageHandler(
        coordinator, contentWorld: .page, name: "thumbnail")
      view.configuration.userContentController.addScriptMessageHandler(
        coordinator, contentWorld: .page, name: "stepText")
      view.navigationDelegate = coordinator
      #if os(macOS)
        view.underPageBackgroundColor = .windowBackgroundColor
      #else
        view.scrollView.keyboardDismissMode = .interactive
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isOpaque = false
        view.backgroundColor = .clear
      #endif
      coordinator.web = view
      if let url = TranscriptResources.page, view.url == url, !view.isLoading {
        coordinator.pageReady()
      } else {
        coordinator.load()
      }
    }

    private static func detach(_ view: WKWebView, coordinator: TranscriptBridge) {
      view.configuration.userContentController.removeScriptMessageHandler(forName: "transcript")
      view.configuration.userContentController.removeScriptMessageHandler(
        forName: "thumbnail", contentWorld: .page)
      view.configuration.userContentController.removeScriptMessageHandler(
        forName: "stepText", contentWorld: .page)
      view.navigationDelegate = nil
      coordinator.web = nil
      coordinator.pending?.cancel()
      view.stopLoading()
    }

    @MainActor
    public final class TranscriptBridge: NSObject, WKNavigationDelegate, WKScriptMessageHandler,
      WKScriptMessageHandlerWithReply
    {
      fileprivate weak var web: WKWebView?
      fileprivate var pending: Task<Void, Never>?
      private var current: TranscriptWebView
      private var sent: [ConversationTimelineEntry]?
      private var dirty = false
      private var ready = false
      private var dark = false
      private var jump = 0
      private var generation = 0
      private var failed = false

      fileprivate init(_ initial: TranscriptWebView) { current = initial }

      fileprivate func load() {
        generation += 1
        pending?.cancel()
        pending = nil
        ready = false
        sent = nil
        guard let url = TranscriptResources.page else {
          report("Transcript resources are missing.")
          return
        }
        web?.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
      }

      private func report(_ message: String) {
        Task { @MainActor [weak self] in
          guard let self, self.web != nil else { return }
          self.current.onAction(.error(message))
        }
      }

      public func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
      ) {
        decisionHandler(
          action.request.url == TranscriptResources.page && action.targetFrame?.isMainFrame == true
            ? .allow : .cancel)
      }

      public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if failed {
          report("Transcript process stopped. Reopen this conversation.")
          return
        }
        failed = true
        load()
      }

      public func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
      ) {
        report(error.localizedDescription)
      }

      public func webView(
        _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error
      ) {
        report(error.localizedDescription)
      }

      fileprivate func update(_ view: TranscriptWebView, dark: Bool) {
        let changed =
          dark != self.dark || view.entries != current.entries || view.scale != current.scale
          || view.online != current.online || view.state != current.state
          || view.jump != current.jump || view.hasOlder != current.hasOlder
          || view.hasNewer != current.hasNewer
          || view.topInset != current.topInset || view.bottomInset != current.bottomInset
        self.dark = dark
        current = view
        if changed {
          dirty = true
          schedule()
        }
      }

      fileprivate func pageReady() {
        ready = true
        schedule()
      }

      private func schedule() {
        guard ready, pending == nil else { return }
        let version = generation
        pending = Task { @MainActor [weak self] in
          guard let self, let web, !Task.isCancelled else { return }
          defer {
            if version == generation {
              pending = nil
              if dirty { schedule() }
            }
          }
          do {
            if sent != nil && current.state == .running {
              try await Task.sleep(for: .milliseconds(33))
            }
            dirty = false
            let snapshot = current
            let appearance = dark
            var entries = snapshot.entries
            #if os(iOS)
              if sent?.isEmpty ?? true, !snapshot.hasNewer {
                entries = TranscriptDelta.firstPaint(entries, anchor: snapshot.initialPosition?.0)
              }
            #endif
            let partial = entries.count < snapshot.entries.count
            let delta = try await TranscriptDelta.encoded(previous: sent, current: entries)
            guard generation == version && !Task.isCancelled else { return }
            var packet: [String: Any] = [:]
            #if os(iOS)
              packet["touchScrolling"] = true
            #endif
            packet["hasOlder"] = !partial && snapshot.hasOlder
            packet["hasNewer"] = snapshot.hasNewer
            packet["topInset"] = Double(snapshot.topInset)
            packet["bottomInset"] = Double(snapshot.bottomInset)
            if sent?.isEmpty ?? true, let (id, y) = snapshot.initialPosition {
              packet["anchor"] = id
              packet["offset"] = y
            }
            packet["dark"] = appearance
            packet["scale"] = Double(snapshot.scale)
            packet["online"] = snapshot.online
            packet["state"] = snapshot.state.rawValue
            packet["scrollToBottom"] = snapshot.jump != jump
            let _: Any? = try await web.callAsyncJavaScript(
              """
              window.transcript.apply(Object.assign(JSON.parse(delta), packet))
              if (partial && !document.hidden) await new Promise(requestAnimationFrame)
              """,
              arguments: ["delta": delta, "packet": packet, "partial": partial], in: nil,
              contentWorld: .page)
            guard generation == version && !Task.isCancelled else { return }
            sent = entries
            if partial { dirty = true }
            jump = snapshot.jump
            failed = false

          } catch is CancellationError {
            return
          } catch {
            if generation == version && !Task.isCancelled { report(error.localizedDescription) }
          }
        }
      }

      private func ownsMessage(_ id: String, path: String) -> Bool {
        current.online
          && current.entries.contains { entry in
            guard case .message(let item) = entry else { return false }
            return item.id == id
              && (item.role == .assistant || (item.role == .user && item.images?.contains(path) == true))
          }
      }

      public func userContentController(
        _ controller: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor (Any?, String?) -> Void
      ) {
        guard let web, message.webView === web, message.frameInfo.isMainFrame,
          let body = message.body as? [String: Any], let id = body["id"] as? String
        else {
          replyHandler(nil, "Invalid transcript request")
          return
        }
        if message.name == "stepText" {
          for case .activityRun(let run) in current.entries {
            guard let item = run.items.first(where: { $0.id == id }) else { continue }
            Task { replyHandler(await TranscriptDelta.Step.detail(item), nil) }
            return
          }
          replyHandler(nil, "Step unavailable")
          return
        }
        guard let path = body["path"] as? String, ownsMessage(id, path: path), let fetch = current.attachment
        else {
          replyHandler(nil, "Attachment unavailable")
          return
        }
        let version = generation
        Task { [weak self] in
          do {
            let bytes = try await fetch(id, path)
            guard let self, self.web != nil, self.generation == version, self.ownsMessage(id, path: path)
            else {
              replyHandler(nil, "Message removed")
              return
            }
            let image = try await TranscriptImage.thumbnail(bytes)
            replyHandler(image, nil)
          } catch {
            replyHandler(nil, error.localizedDescription)
          }
        }
      }

      public func userContentController(
        _ controller: WKUserContentController, didReceive message: WKScriptMessage
      ) {
        guard let web, message.webView === web, message.frameInfo.isMainFrame,
          let body = message.body as? [String: Any], let action = body["action"] as? String
        else { return }
        switch action {
        case "ready": pageReady()
        case "position":
          if let id = body["id"] as? String, let y = body["y"] as? Double {
            current.onAction(.position(id, y))
          }
        case "older": current.onAction(.older)
        case "newer": current.onAction(.newer)
        case "detail":
          if current.online, let id = body["id"] as? String { current.onAction(.detail(id)) }
        case "scrollStateChanged":
          if let pinned = body["pinned"] as? Bool { current.onAction(.pinned(pinned)) }
        case "copyCode":
          if let text = body["text"] as? String { current.onAction(.copy(text)) }
        case "preview", "download":
          guard let id = body["id"] as? String, let path = body["path"] as? String, ownsMessage(id, path: path)
          else { return }
          current.onAction(action == "preview" ? .preview(id, path) : .download(id, path))
        case "openLink":
          if let string = body["url"] as? String, let url = URL(string: string),
            let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
            url.host != nil
          {
            current.onAction(.link(url))
          }
        case "answerQuestion":
          guard current.online, let id = body["id"] as? String,
            case .questionPrompt(let prompt) = current.entries.first(where: { $0.id == id }),
            !prompt.isResolved
          else { return }
          current.onAction(.question(prompt))
        case "openFile", "openDiff":
          guard current.online, let id = body["id"] as? String else { return }
          for case .activityRun(let run) in current.entries {
            guard let item = run.items.first(where: { $0.id == id }) else { continue }
            let step = TranscriptDelta.Step(item)
            if action == "openDiff" && step.diff { current.onAction(.diff) }
            if action == "openFile", let path = step.path { current.onAction(.file(path)) }
            return
          }
        default: break
        }
      }
    }
  }
  #if os(macOS)
    extension TranscriptWebView: NSViewRepresentable {
      public func makeNSView(context: Context) -> WKWebView {
        makeWebView(context.coordinator)
      }

      public func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.update(self, dark: scheme == .dark)
      }

      public static func dismantleNSView(_ view: WKWebView, coordinator: TranscriptBridge) {
        detach(view, coordinator: coordinator)
      }
    }
  #else
    extension TranscriptWebView: UIViewRepresentable {
      public func makeUIView(context: Context) -> WKWebView {
        makeWebView(context.coordinator)
      }

      public func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.update(self, dark: scheme == .dark)
      }

      public static func dismantleUIView(_ view: WKWebView, coordinator: TranscriptBridge) {
        detach(view, coordinator: coordinator)
      }
    }
  #endif
#endif
