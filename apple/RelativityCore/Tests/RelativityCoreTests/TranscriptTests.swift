import XCTest

@testable import RelativityCore

final class TranscriptTests: XCTestCase {
  func testIncrementalTranscript() throws {
    let a = ConversationTimelineEntry.message(TimelineItem(id: "a", role: .user, text: "hi"))
    let b = ConversationTimelineEntry.message(
      TimelineItem(id: "b", role: .assistant, text: "answer"))
    let updated = ConversationTimelineEntry.message(
      TimelineItem(id: "b", role: .assistant, text: "answer!"))
    let change = TranscriptDelta(previous: [a, b], current: [a, updated])
    XCTAssertEqual(change.entries.map(\.id), ["msg:b"])
    XCTAssertNil(change.order)
    let removal = TranscriptDelta(previous: [a, b], current: [b])
    XCTAssertEqual(removal.remove, ["msg:a"])
    XCTAssertEqual(removal.order, ["msg:b"])
    let reset = TranscriptDelta(previous: nil, current: [])
    XCTAssertTrue(reset.reset)
    XCTAssertNotNil(TranscriptResources.page)
  }
}

#if os(macOS) || os(iOS)
  import SwiftUI
  import WebKit

  extension TranscriptTests {
    @MainActor
    func testWebKitRoundTrip() async throws {
      #if os(macOS)
        guard ProcessInfo.processInfo.environment["RELATIVITY_WEBKIT_TEST"] == "1" else {
          throw XCTSkip(
            "Set RELATIVITY_WEBKIT_TEST=1 in a graphical login to run the WKWebView test.")
        }
      #endif
      let page = try XCTUnwrap(TranscriptResources.page)
      let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 700))
      let entry = ConversationTimelineEntry.message(
        TimelineItem(id: "1", role: .assistant, text: "**hello**"))
      var errors = [String]()
      let screen = TranscriptWebView(
        entries: [entry], scale: 1, online: true, state: .idle, jump: 0
      ) { event in
        if case .error(let error) = event { errors.append(error) }
      }
      let bridge = screen.makeCoordinator()
      screen.mount(web, coordinator: bridge)
      #if os(macOS)
        defer { TranscriptWebView.dismantleNSView(web, coordinator: bridge) }
      #else
        defer { TranscriptWebView.dismantleUIView(web, coordinator: bridge) }
      #endif
      for _ in 0..<100 {
        try await Task.sleep(for: .milliseconds(50))
        if !web.isLoading && web.url == page {
          let result = try await web.evaluateJavaScript(
            "document.querySelector('strong')?.textContent || ''")
          if result as? String == "hello" { return }
        }
        if !errors.isEmpty { break }
      }
      XCTFail("No rendered entry: \(errors)")
    }
  }
#endif
