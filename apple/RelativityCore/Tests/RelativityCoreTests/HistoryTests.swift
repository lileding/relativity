import XCTest

@testable import RelativityCore

final class HistoryTests: XCTestCase {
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
