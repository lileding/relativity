import Foundation

public struct HistoryPage: Codable, Sendable, Equatable {
  let messages: [TimelineItem]
  let olderCursor: Int?
  let newerCursor: Int?
  let throughSeq: UInt64
  let generation: UInt64
  let delta: Bool
  let usage: JSONValue?
  let commands: JSONValue?
}

// The visible range can be far from the live tail. Only sync replies advance through.
struct HistoryWindow {
  private(set) var items: [TimelineItem] = []
  private(set) var tail: [TimelineItem] = []
  private(set) var older: Int?
  private(set) var newer: Int?
  private(set) var through: UInt64 = 0
  var readingPosition: Int?
  var generation: UInt64 = 0
  private var tailOlder: Int?
  private var previews: [String: TimelineItem] = [:]

  mutating func replace(_ page: [TimelineItem], older: Int?, through: UInt64) {
    if readingPosition != nil, let last = items.last?.position, let first = page.first?.position,
      first > last
    {
      tail = Array(page.suffix(100))
      tailOlder = older
      newer = last
      self.through = through
      return
    }
    previews.removeAll()
    items = page
    self.older = older
    newer = nil
    self.through = through
    saveTail()
  }

  private mutating func saveTail() {
    tail = items.suffix(100).map { item in
      if let preview = previews[item.id], preview.lastSeq == item.lastSeq { return preview }
      return item
    }
    tailOlder = items.count > 100 ? tail.first?.position : older
  }

  mutating func latest() {
    readingPosition = nil
    previews.removeAll()
    items = tail
    older = tailOlder
    newer = nil
  }

  mutating func prepend(_ page: [TimelineItem], older: Int?) {
    items = page + items
    self.older = older
    let keep = Self.visibleCount(items)
    if items.count > keep {
      items.removeLast(items.count - keep)
      newer = items.last?.position
    }
    prunePreviews()
    if newer == nil { saveTail() }
  }

  mutating func append(_ page: [TimelineItem], newer: Int?) {
    items += page
    self.newer = newer
    if newer == nil { items = Self.updating(items, with: tail) }
    trimTop()
    prunePreviews()
    if newer == nil { saveTail() }
  }

  // Count a collapsed activity as one row. Bound raw records even for a single long run.
  private static func visibleCount(_ ordered: some Collection<TimelineItem>) -> Int {
    guard ordered.count > 150 else { return ordered.count }
    var rows = 0
    var inRun = false
    var count = 0
    for item in ordered.prefix(900) {
      let activity =
        item.role == .thought
        || (item.role == .tool
          && item.toolCall?.name.lowercased() != "ask_question"
          && item.toolCall?.title?.lowercased() != "run ask_question")
      if !activity || !inRun { rows += 1 }
      if rows > 150 { break }
      inRun = activity
      count += 1
    }
    return count
  }

  private mutating func trimTop() {
    let keep = Self.visibleCount(items.reversed())
    if items.count > keep {
      items.removeFirst(items.count - keep)
      older = items.first?.position
    }
  }

  private static func updating(_ current: [TimelineItem], with updates: [TimelineItem])
    -> [TimelineItem]
  {
    let first = current.first?.position ?? Int.min
    var result = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
    for item in updates where (item.position ?? 0) >= first {
      if let old = result[item.id], (old.lastSeq ?? 0) >= (item.lastSeq ?? 0) { continue }
      result[item.id] = item
    }
    return result.values.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
  }

  mutating func merge(_ page: [TimelineItem], through: UInt64) {
    guard through > self.through else { return }
    self.through = through
    if let newer {
      items = Self.updating(items, with: page.filter { ($0.position ?? 0) <= newer })
      let updated = Self.updating(tail, with: page)
      tail = Array(updated.suffix(100))
      if updated.count > 100 { tailOlder = tail.first?.position }
    } else {
      let updated = Self.updating(items, with: page)
      let keep = Self.visibleCount(updated.reversed())
      if updated.count > keep, let readingPosition,
        let first = updated.suffix(keep).first?.position,
        readingPosition < first
      {
        tail = Array(updated.suffix(100))
        tailOlder = tail.first?.position
        items = Array(updated.prefix(Self.visibleCount(updated)))
        newer = items.last?.position
        prunePreviews()
        return
      }
      items = Array(updated.suffix(keep))
      if keep < updated.count { older = items.first?.position }
      prunePreviews()
      saveTail()
    }
  }

  private mutating func prunePreviews() {
    guard !previews.isEmpty else { return }
    let visible = Set(items.map(\.id))
    previews = previews.filter { visible.contains($0.key) }
  }

  mutating func expand(_ item: TimelineItem) {
    guard let index = items.firstIndex(where: { $0.id == item.id }),
      items[index].lastSeq == item.lastSeq
    else { return }
    if items[index].hasDetail == true { previews[item.id] = items[index] }
    items[index] = item
  }
}
