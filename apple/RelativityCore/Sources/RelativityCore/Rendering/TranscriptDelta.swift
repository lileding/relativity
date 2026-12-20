import Foundation

enum TranscriptResources {
  static var page: URL? {
    Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "Transcript")
  }
}

struct TranscriptDelta: Encodable {
  let reset: Bool
  let entries: [Row]
  let remove: [String]
  let order: [String]?

  struct Row: Encodable {
    let id: String
    let role: String
    var text: String?
    var steps: [Step]?
    var resolved: Bool?
    var options: [String]?
    var hasDetail: Bool?
    var messageID: String?
    var images: [String]?

    init(_ entry: ConversationTimelineEntry) {
      id = entry.id
      switch entry {
      case .message(let item):
        role = item.role.rawValue
        text = item.text
        hasDetail = item.hasDetail
        messageID = item.id
        images = item.images
      case .activityRun(let run):
        role = "activity"
        steps = run.items.map(Step.init)
      case .questionPrompt(let prompt):
        role = "question"
        resolved = prompt.isResolved
        if prompt.isCodex && !prompt.isResolved && prompt.questions.count == 1 {
          options = prompt.questions.first?.options.map(\.displayText)
        }
        text =
          (prompt.isResolved ? "Answered · " : "")
          + prompt.questions.map(\.question).joined(separator: "\n")
      }
    }
  }

  struct Step: Encodable {
    let id: String
    let title: String
    let status: String
    let path: String?
    let diff: Bool
    let hasDetail: Bool?

    init(_ item: TimelineItem) {
      id = item.id
      hasDetail = item.hasDetail
      let description = ConversationTimeline.readableStepTitle(for: item)
      title = description.title
      status = item.toolCall?.status ?? "completed"
      path = (title.hasPrefix("Read ") || title.hasPrefix("Edit ")) ? description.detail : nil
      diff = item.toolCall?.diffText != nil
    }

    // Collapsed runs only need labels and status. Format the payload on demand.
    static func detail(_ item: TimelineItem) async -> String {
      let description = ConversationTimeline.readableStepTitle(for: item)
      return [
        description.detail == item.text ? nil : description.detail, item.text,
        item.toolCall?.rawInput?.prettyPrinted,
        item.toolCall?.rawOutput?.prettyPrinted, item.toolCall?.diffText,
      ]
      .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
  }

  static func firstPaint(_ entries: [ConversationTimelineEntry], anchor: String? = nil)
    -> [ConversationTimelineEntry]
  {
    guard entries.count > 12 else { return entries }
    guard let anchor else { return Array(entries.suffix(12)) }
    guard let index = entries.firstIndex(where: { $0.id == anchor }) else { return entries }
    let start = min(max(0, index - 2), entries.count - 12)
    return Array(entries[start..<(start + 12)])
  }

  static func encoded(
    previous: [ConversationTimelineEntry]?, current: [ConversationTimelineEntry]
  ) async throws -> String {
    try Task.checkCancellation()
    let delta = TranscriptDelta(previous: previous, current: current)
    return String(decoding: try JSONEncoder().encode(delta), as: UTF8.self)
  }

  init(previous: [ConversationTimelineEntry]?, current: [ConversationTimelineEntry]) {
    reset = previous == nil
    let old = previous ?? []
    let oldIDs = old.map(\.id)
    let newIDs = current.map(\.id)
    if oldIDs == newIDs {
      entries = zip(old, current).compactMap { $0 == $1 ? nil : Row($1) }
      remove = []
      order = nil
    } else {
      let lookup = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
      entries = current.compactMap { lookup[$0.id] == $0 ? nil : Row($0) }
      let remaining = Set(newIDs)
      remove = oldIDs.filter { !remaining.contains($0) }
      order = newIDs.starts(with: oldIDs) ? nil : newIDs
    }
  }
}
