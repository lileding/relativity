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
    if items.count > 150 {
      items.removeLast(items.count - 150)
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

  private mutating func trimTop() {
    if items.count > 150 {
      items.removeFirst(items.count - 150)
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
      if updated.count > 150, let readingPosition, let first = updated.suffix(150).first?.position,
        readingPosition < first
      {
        tail = Array(updated.suffix(100))
        tailOlder = tail.first?.position
        items = Array(updated.prefix(150))
        newer = items.last?.position
        return
      }
      items = updated
      trimTop()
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
