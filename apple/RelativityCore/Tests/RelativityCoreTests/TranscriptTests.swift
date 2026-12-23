import XCTest

@testable import RelativityCore

final class TranscriptTests: XCTestCase {
  func testCollapsedActivityDoesNotEncodeDetail() async throws {
    let item = TimelineItem(id: "t", role: .tool, text: String(repeating: "payload", count: 1000))
    let entries = ConversationTimeline.project([item])
    let encoded = try await TranscriptDelta.encoded(previous: nil, current: entries)
    XCTAssertFalse(encoded.contains(String(repeating: "payload", count: 20)))
    XCTAssertLessThan(encoded.utf8.count, 1024)
  }

  func testEncodedDeltaPreservesUnicodeAndIncrementalUpdates() async throws {
    let first = ConversationTimelineEntry.message(TimelineItem(id: "1", role: .user, text: "hi"))
    let next = ConversationTimelineEntry.message(
      TimelineItem(id: "2", role: .assistant, text: "模型\n\"</script>\""))
    let encoded = try await TranscriptDelta.encoded(previous: [first], current: [first, next])
    let packet = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
    let rows = try XCTUnwrap(packet["entries"] as? [[String: Any]])
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?["text"] as? String, "模型\n\"</script>\"")
    XCTAssertEqual(packet["reset"] as? Bool, false)
  }

  func testFirstPaintThenBackfillPreservesRowsAndOrder() {
    let entries = (0..<100).map {
      ConversationTimelineEntry.message(TimelineItem(id: String($0), role: .assistant, text: "row"))
    }
    let first = TranscriptDelta.firstPaint(entries)
    XCTAssertEqual(first.last, entries.last)
    XCTAssertFalse(first.isEmpty)
    XCTAssertLessThan(first.count, entries.count)
    XCTAssertEqual(TranscriptDelta.firstPaint(first), first)
    let backfill = TranscriptDelta(previous: first, current: entries)
    XCTAssertFalse(backfill.reset)
    XCTAssertEqual(backfill.order, entries.map(\.id))
    XCTAssertEqual(backfill.entries.map(\.id) + first.map(\.id), entries.map(\.id))
  }

  func testFirstPaintIncludesSavedReadingPosition() {
    let entries = (0..<100).map {
      ConversationTimelineEntry.message(TimelineItem(id: String($0), role: .assistant, text: "row"))
    }
    let first = TranscriptDelta.firstPaint(entries, anchor: "msg:48")
    XCTAssertTrue(first.contains(entries[48]))
    XCTAssertLessThan(first.count, entries.count)
    XCTAssertEqual(TranscriptDelta(previous: first, current: entries).order, entries.map(\.id))
    XCTAssertEqual(TranscriptDelta.firstPaint(entries, anchor: "missing"), entries)
  }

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
  import CoreText
  import SwiftUI
  import WebKit

  extension TranscriptTests {
    func testFilePreviewPreservesOriginalForSharingAndExport() async throws {
      let bytes = Data("int x;\r\n".utf8)
      let file = try await TranscriptFile(path: "/project/src/linux_fence.c", data: bytes, line: 73)
      XCTAssertEqual(file.name, "linux_fence.c")
      XCTAssertEqual(file.line, 73)
      XCTAssertEqual(file.url.lastPathComponent, file.name)
      XCTAssertEqual(try Data(contentsOf: file.url), bytes)
      XCTAssertEqual(file.data, bytes)
      guard case .source(let text) = file.content else { return XCTFail("Expected source") }
      XCTAssertEqual(text, "int x;\r\n")
      for name in ["blob.any", "bad.png", "bad.pdf"] {
        let bytes = Data([0, 255, 43, 10])
        let file = try await TranscriptFile(path: name, data: bytes)
        guard case .unavailable = file.content else { return XCTFail("Expected fallback") }
        XCTAssertEqual(try Data(contentsOf: file.url), bytes)
        XCTAssertEqual(file.data, bytes)
      }
      let html = try await TranscriptFile(
        path: "Design.HTM", data: Data("<button>OK</button>".utf8))
      guard case .html = html.content else { return XCTFail("Expected isolated HTML") }
    }

    func testMarkdownPreviewKeepsSourceAndOriginalBytes() async throws {
      let text = "# 中文报告\r\n\r\n| 位置 | 说明 |\r\n|---|---|\r\n| [file.c](file.c#L7) | 测试 |"
      for name in ["sites.md", "Analysis.MARKDOWN", "Report.Md"] {
        let file = try await TranscriptFile(path: name, data: Data(text.utf8))
        guard case .markdown(let body) = file.content else { return XCTFail("Expected Markdown") }
        XCTAssertEqual(body, text)
        XCTAssertEqual(try Data(contentsOf: file.url), Data(text.utf8))
        XCTAssertEqual(file.data, Data(text.utf8))
      }
      let broken = try await TranscriptFile(path: "invalid.md", data: Data([0xff, 0x00]))
      guard case .unavailable = broken.content else { return XCTFail("Expected fallback") }
    }

    func testComposerUsesBundledMonoAndChineseFallback() throws {
      let page = try XCTUnwrap(TranscriptResources.page)
      let directory = page.deletingLastPathComponent()
      let license = try String(
        contentsOf: directory.appendingPathComponent("GoogleSansCode-OFL.txt"), encoding: .utf8)
      XCTAssertTrue(license.contains("SIL OPEN FONT LICENSE"))
      for size: CGFloat in [14, 18, 24] {
        let font = ConversationFont.composer(size: size)
        XCTAssertEqual(CTFontCopyPostScriptName(font) as String, "GoogleSansCode-Regular")
        XCTAssertEqual(CTFontGetSize(font), size)
        let chinese = CTFontCreateForString(font, "中" as CFString, CFRange(location: 0, length: 1))
        XCTAssertEqual(CTFontCopyPostScriptName(chinese) as String, "PingFangSC-Regular")
        let narrow = CTLineCreateWithAttributedString(
          NSAttributedString(string: "iiii", attributes: [.font: font]))
        let wide = CTLineCreateWithAttributedString(
          NSAttributedString(string: "WWWW", attributes: [.font: font]))
        XCTAssertEqual(
          CTLineGetTypographicBounds(narrow, nil, nil, nil),
          CTLineGetTypographicBounds(wide, nil, nil, nil), accuracy: 0.01)
      }
    }

    @MainActor
    func testSourceLineNumbersStayBesideTextOnNarrowScreens() async throws {
      #if os(macOS)
        guard ProcessInfo.processInfo.environment["RELATIVITY_WEBKIT_TEST"] == "1" else {
          throw XCTSkip("Run with RELATIVITY_WEBKIT_TEST=1 in a graphical login.")
        }
      #endif
      let text = String(repeating: "0123456789", count: 8) + String(repeating: "\nline", count: 37)
      let file = try await TranscriptFile(path: "report.txt", data: Data(text.utf8))
      let preview = TextAttachmentPreview(
        content: file.content, file: file, size: 16, failed: .constant(false))
      let coordinator = preview.makeCoordinator()
      let web = preview.makeWebView(coordinator)
      web.frame = CGRect(x: 0, y: 0, width: 375, height: 680)
      defer { withExtendedLifetime(coordinator) { web.stopLoading() } }
      for _ in 0..<100 {
        try await Task.sleep(for: .milliseconds(50))
        if web.isLoading { continue }
        let result = try await web.evaluateJavaScript(
          """
          (() => {
            const numbers = document.querySelector('#numbers')
            if (!numbers?.textContent) return null
            const gutter = numbers.getBoundingClientRect()
            const body = document.querySelector('code').parentElement.getBoundingClientRect()
            return [gutter.top === body.top, gutter.right <= body.left,
                    gutter.height === body.height, body.width > innerWidth]
          })()
          """)
        if let checks = result as? [Bool] {
          XCTAssertEqual(checks, [true, true, true, true])
          return
        }
      }
      XCTFail("The source preview did not render.")
    }

    @MainActor
    func testMarkdownMathUsesBundledSVG() async throws {
      #if os(macOS)
        guard ProcessInfo.processInfo.environment["RELATIVITY_WEBKIT_TEST"] == "1" else {
          throw XCTSkip("Run with RELATIVITY_WEBKIT_TEST=1 in a graphical login.")
        }
      #endif
      let text = #"""
        能量 \(E=mc^2\) 和 $\pdv{\psi}{t}$

        \[\forall n\in\mathbb N,\quad Q(F^n(x))=Q(F^n(y))\]

        $$\begin{pmatrix}1&2\\3&4\end{pmatrix}$$
        """#
      let file = try await TranscriptFile(path: "physics.md", data: Data(text.utf8))
      let preview = TextAttachmentPreview(
        content: file.content, file: file, size: 16, failed: .constant(false))
      let coordinator = preview.makeCoordinator()
      let web = preview.makeWebView(coordinator)
      web.frame = CGRect(x: 0, y: 0, width: 375, height: 680)
      defer { withExtendedLifetime(coordinator) { web.stopLoading() } }
      for _ in 0..<100 {
        try await Task.sleep(for: .milliseconds(50))
        if web.isLoading { continue }
        let result = try await web.evaluateJavaScript(
          """
          (() => {
            const formulas = [...document.querySelectorAll('.report .math svg')]
            if (formulas.length !== 4) return false
            return formulas.every(svg => svg.querySelector('path') && svg.getBoundingClientRect().width > 0)
              && !document.querySelector('[data-mml-node="merror"]')
          })()
          """)
        if result as? Bool == true {
          let copied = try await web.callAsyncJavaScript(
            """
            const selection = getSelection()
            selection.selectAllChildren(document.querySelector('.report p'))
            await new Promise(resolve => setTimeout(resolve, 50))
            const sources = [...document.querySelectorAll('.math.selected .math-source')]
            if (sources.length !== 2 || sources.some(n => getComputedStyle(n).opacity !== '0')) return ''
            return selection.toString()
            """, arguments: [:], in: nil, contentWorld: .page)
          XCTAssertEqual(copied as? String, text.components(separatedBy: "\n")[0])
          return
        }
      }
      XCTFail("The bundled Markdown equations did not render.")
    }

    #if os(macOS)
      @MainActor
      func testMacAttachmentScrollbars() async throws {
        guard ProcessInfo.processInfo.environment["RELATIVITY_WEBKIT_TEST"] == "1" else {
          throw XCTSkip("Run with RELATIVITY_WEBKIT_TEST=1 in a graphical login.")
        }
        let text =
          "| A | B | C | D | E | F |\n|---|---|---|---|---|---|\n"
          + String(repeating: "| a | b | c | d | e | f |\n", count: 100)
        let file = try await TranscriptFile(path: "table.md", data: Data(text.utf8))
        let preview = TextAttachmentPreview(
          content: file.content, file: file, size: 16, failed: .constant(false))
        let coordinator = preview.makeCoordinator()
        let web = preview.makeWebView(coordinator)
        web.frame = CGRect(x: 0, y: 0, width: 520, height: 320)
        defer { withExtendedLifetime(coordinator) { web.stopLoading() } }
        for _ in 0..<100 {
          try await Task.sleep(for: .milliseconds(50))
          if web.isLoading { continue }
          let result = try await web.evaluateJavaScript(
            """
            (() => {
              const table = document.querySelector('.report .table')
              if (!table) return null
              const vertical = innerWidth - document.documentElement.clientWidth
              table.style.border = 'none'
              const horizontal = table.offsetHeight - table.clientHeight
              table.scrollLeft = 100
              scrollTo(0, 100)
              const offsets = [scrollY, table.scrollLeft]
              document.body.replaceChildren('Short')
              return [vertical, horizontal, ...offsets, innerWidth - document.documentElement.clientWidth]
            })()
            """)
          if let sizes = result as? [Int] {
            XCTAssertEqual(sizes, [10, 10, 100, 100, 0])
            return
          }
        }
        XCTFail("The Markdown table did not render.")
      }
    #endif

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
      let path = "/workspace/水波如何记住过去.pdf"
      let text = "**hello**\n\n:codex-file-citation{path=\"\(path)\" purpose=\"output\"}"
      let entry = ConversationTimelineEntry.message(
        TimelineItem(id: "1", role: .assistant, text: text))
      var errors = [String]()
      var earlierRequests = 0
      var previews = [String]()
      let screen = TranscriptWebView(
        entries: [entry], scale: 1, online: true, state: .idle, jump: 0, hasOlder: true
      ) { event in
        if case .older = event { earlierRequests += 1 }
        if case .preview(let id, let file, _) = event { previews.append(id + file) }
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
          if result as? String == "hello", earlierRequests == 1 {
            let icon = try await web.evaluateJavaScript(
              "document.querySelector('button[aria-label=Copy]')?.textContent === ''")
            XCTAssertEqual(icon as? Bool, true)
            let loaded = try await web.callAsyncJavaScript(
              """
              const faces = await document.fonts.load('18px "Google Sans Code"', 'vm_fault')
              return faces.length > 0 && faces.every(face => face.status === 'loaded') &&
                getComputedStyle(document.querySelector("strong")).fontFamily.includes("Google Sans Code")
              """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(loaded as? Bool, true)
            XCTAssertTrue(previews.isEmpty)
            let output = try await web.evaluateJavaScript(
              """
              document.querySelector('.output button')?.click()
              document.querySelector('.output')?.innerText.includes('水波如何记住过去.pdf') &&
                !main.innerText.includes('/workspace/')
              """)
            XCTAssertEqual(output as? Bool, true)
            let result = try await web.evaluateJavaScript(
              """
              window.transcript.apply({topInset:52,bottomInset:120,hasOlder:false,entries:[{id:'old',role:'assistant',
                text:'older paragraph\\n\\n'.repeat(80)}],order:['old','msg:1']})
              document.querySelector('article').dataset.id === 'old' && scrollY > 0 &&
              main.lastElementChild.getBoundingClientRect().bottom <= innerHeight - 119
              """)
            XCTAssertEqual(result as? Bool, true)
            XCTAssertEqual(previews, ["1" + path])
            return
          }
        }
        if !errors.isEmpty { break }
      }
      XCTFail("Expected rendered content and one short-page backfill: \(errors)")
    }
  }
#endif
