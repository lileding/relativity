import XCTest

@testable import RelativityCore

final class HistoryTests: XCTestCase {
  func testCollapsedPagesKeepVisibleHistoryAndLiveTail() {
    func page(_ start: Int) -> [TimelineItem] {
      (start..<(start + 30)).map {
        TimelineItem(
          id: String($0), role: $0 % 30 == 0 ? .assistant : .tool, text: "text", position: $0)
      }
    }
    var window = HistoryWindow()
    window.replace(page(600), older: 600, through: 630)
    for start in stride(from: 570, through: 0, by: -30) {
      window.prepend(page(start), older: start == 0 ? nil : start)
    }
    XCTAssertNil(window.newer)
    XCTAssertEqual(window.items.count, 630)
    window.readingPosition = 0
    window.merge(page(630), through: 660)
    XCTAssertNil(window.newer)
    XCTAssertEqual(window.items.last?.position, 659)
    XCTAssertEqual(window.items.first?.position, 0)
    XCTAssertEqual(window.tail.count, 100)
    window.latest()
    XCTAssertEqual(window.older, 560)
  }

  func testConsecutiveToolPagesRemainBoundedAndReversible() {
    var window = HistoryWindow()
    let items = (0..<1200).map {
      TimelineItem(id: String($0), role: .tool, text: "tool", position: $0)
    }
    window.replace(Array(items.suffix(30)), older: 1170, through: 1200)
    for start in stride(from: 1140, through: 0, by: -30) {
      window.prepend(Array(items[start..<(start + 30)]), older: start == 0 ? nil : start)
    }
    XCTAssertGreaterThan(window.items.count, 150)
    XCTAssertLessThanOrEqual(window.items.count, 900)
    XCTAssertEqual(window.newer, window.items.last?.position)
    while let last = window.newer, last < 1199 {
      let end = min(1199, last + 30)
      window.append(Array(items[(last + 1)...end]), newer: end == 1199 ? nil : end)
      guard window.items.last?.position == end else { return XCTFail("No progress") }
    }
    XCTAssertEqual(window.older, window.items.first?.position)
    XCTAssertEqual(window.items.last?.position, 1199)
  }

  func testWindowAndSyncHaveIndependentCursors() throws {
    func items(_ range: ClosedRange<Int>) -> [TimelineItem] {
      range.map {
        TimelineItem(id: String($0), role: .assistant, text: "m", lastSeq: UInt64($0), position: $0)
      }
    }
    var window = HistoryWindow()
    window.replace(items(151...180), older: 151, through: 180)
    for start in [121, 91, 61, 31, 1] {
      window.prepend(items(start...(start + 29)), older: start == 1 ? nil : start)
    }
    XCTAssertEqual(window.items.count, 150)
    XCTAssertEqual(window.items.first?.id, "1")
    XCTAssertNil(window.older)
    XCTAssertEqual(window.through, 180)
    window.merge(items(181...182), through: 182)
    XCTAssertEqual(window.items.last?.id, "150")
    XCTAssertEqual(window.through, 182)
    window.append(items(151...180), newer: 180)
    XCTAssertEqual(window.items.first?.id, "31")
    window.latest()
    XCTAssertEqual(window.items.last?.id, "182")
    XCTAssertEqual(window.tail.count, 100)
    var revised = items(182...182)
    revised[0].text = "revised"
    revised[0].lastSeq = 183
    window.merge(revised, through: 183)
    window.merge(items(182...182), through: 182)
    XCTAssertEqual(window.items.last?.text, "revised")
    XCTAssertEqual(Set(window.items.map(\.id)).count, window.items.count)
  }

  func testExpandedDetailsStayOutOfTheCachedTail() {
    var preview = TimelineItem(id: "1", role: .assistant, text: "preview", lastSeq: 1, position: 1)
    preview.hasDetail = true
    var window = HistoryWindow()
    window.replace([preview], older: nil, through: 1)
    var full = preview
    full.text = "full"
    full.hasDetail = nil
    window.expand(full)
    window.merge(
      [TimelineItem(id: "2", role: .user, text: "next", lastSeq: 2, position: 2)], through: 2)
    XCTAssertEqual(window.items.first?.text, "full")
    XCTAssertEqual(window.tail.first?.text, "preview")
  }

  func testReadingPositionSurvivesCatchUpAndWindowEviction() {
    var window = HistoryWindow()
    let page = (1...150).map {
      TimelineItem(id: String($0), role: .assistant, text: "m", lastSeq: UInt64($0), position: $0)
    }
    window.replace(page, older: nil, through: 150)
    window.readingPosition = 1
    window.merge(
      [TimelineItem(id: "151", role: .user, text: "new", lastSeq: 151, position: 151)], through: 151
    )
    XCTAssertEqual(window.items.first?.id, "1")
    XCTAssertEqual(window.newer, 150)
    XCTAssertEqual(window.tail.last?.id, "151")
    window.replace(
      [TimelineItem(id: "201", role: .user, text: "burst", lastSeq: 201, position: 201)],
      older: 201, through: 201)
    XCTAssertEqual(window.items.first?.id, "1")
    window.latest()
    XCTAssertEqual(window.items.last?.id, "201")
    XCTAssertNil(window.newer)
  }
}
