import XCTest

@testable import RelativityCore

final class TranscriptAttachmentTests: XCTestCase {
  func testChunkBoundaries() throws {
    var bytes = AttachmentBuffer()
    XCTAssertFalse(try bytes.append(.object(["total": .number(3), "data": .string("YWI=")])))
    XCTAssertThrowsError(try bytes.append(.object(["total": .number(4), "data": .string("Yw==")])))
    XCTAssertThrowsError(try bytes.append(.object(["total": .number(3), "data": .string("")])))
    XCTAssertTrue(try bytes.append(.object(["total": .number(3), "data": .string("Yw==")])))
    XCTAssertEqual(bytes.data, Data("abc".utf8))
    var invalid = AttachmentBuffer()
    XCTAssertThrowsError(
      try invalid.append(.object(["total": .number(20_000_000), "data": .string("QQ==")])))
    XCTAssertThrowsError(
      try invalid.append(.object(["total": .number(1), "data": .string("%%%")])))
    XCTAssertThrowsError(
      try invalid.append(.object(["total": .number(1), "data": .string("YWI=")])))
  }

  func testImageDecoder() async throws {
    let pixel = try XCTUnwrap(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      ))
    let preview = try await TranscriptImage.thumbnail(pixel)
    XCTAssertTrue(preview.hasPrefix("data:image/png;base64,"))
    do {
      _ = try await TranscriptImage.thumbnail(Data("not a picture".utf8))
      XCTFail("Text was accepted as an image")
    } catch is AttachmentError {}
  }
}

#if os(macOS) || os(iOS)
  import WebKit

  extension TranscriptAttachmentTests {
    @MainActor
    func testInteractiveHTMLPreview() async throws {
      #if os(macOS)
        guard ProcessInfo.processInfo.environment["RELATIVITY_WEBKIT_TEST"] == "1" else {
          throw XCTSkip("Run with RELATIVITY_WEBKIT_TEST=1 in a graphical login.")
        }
      #endif
      let source = """
        <!doctype html><meta charset="utf-8">
        <div style="height:3000px"></div>
        <button id="pick" onclick="this.textContent='已选 &amp; 保存'">选择</button>
        <script>
        window.onmessage = () => {
          const button = document.getElementById('pick')
          button.click()
          const rail = innerWidth - document.documentElement.clientWidth
          parent.postMessage(button.textContent + '|' + rail, '*')
        }
        </script>
        """
      let preview = HTMLAttachmentPreview(data: Data(source.utf8))
      let coordinator = preview.makeCoordinator()
      let web = preview.makeWebView(coordinator)
      web.frame = CGRect(x: 0, y: 0, width: 640, height: 420)
      defer { web.stopLoading() }
      XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
      for _ in 0..<100 {
        try await Task.sleep(for: .milliseconds(50))
        if web.isLoading { continue }
        let status = try await web.evaluateJavaScript(
          """
          (() => {
            const frame = document.querySelector('iframe')
            if (!frame) return ''
            if (frame.sandbox.value !== 'allow-scripts' || frame.contentDocument !== null) return 'unexpected access'
            if (window.webkit?.messageHandlers?.transcript) return 'unexpected bridge'
            window.onmessage = event => { document.title = event.data }
            frame.contentWindow.postMessage('pick', '*')
            return document.title
          })()
          """)
        if let title = status as? String, !title.isEmpty {
          let result = title.components(separatedBy: "|")
          XCTAssertEqual(result.first, "已选 & 保存")
          #if os(macOS)
            let rail = try XCTUnwrap(Int(result.last ?? ""))
            XCTAssertEqual(rail, 10)
          #endif
          return
        }
      }
      XCTFail("The isolated document did not respond.")
    }
  }
#endif
