import Foundation

public struct ActivityRun: Identifiable, Equatable, Sendable {
    public let id: String
    public let items: [TimelineItem]

    public init(items: [TimelineItem]) {
        self.items = items
        if let first = items.first {
            if let seq = first.firstSeq {
                self.id = "run:\(seq)"
            } else {
                self.id = "run:\(first.id)"
            }
        } else {
            self.id = "run:empty"
        }
    }

    public var stepCount: Int { items.count }

    public var thoughtCount: Int {
        items.reduce(into: 0) { count, item in
            if item.role == .thought { count += 1 }
        }
    }

    public var toolItems: [TimelineItem] {
        items.filter { $0.role == .tool }
    }

    public var completedToolCount: Int {
        toolItems.reduce(into: 0) { count, item in
            if item.toolCall?.status == "completed" { count += 1 }
        }
    }

    public var failedToolCount: Int {
        toolItems.reduce(into: 0) { count, item in
            if item.toolCall?.status == "failed" { count += 1 }
        }
    }

    public var activeToolCount: Int {
        toolItems.reduce(into: 0) { count, item in
            let st = item.toolCall?.status
            if st != "completed" && st != "failed" { count += 1 }
        }
    }

    public var latestActiveItem: TimelineItem? {
        let activeTools = toolItems.enumerated().filter { _, item in
            let st = item.toolCall?.status
            return st != "completed" && st != "failed"
        }
        if let best = activeTools.max(by: { lhs, rhs in
            let lSeq = lhs.element.lastSeq ?? lhs.element.firstSeq ?? 0
            let rSeq = rhs.element.lastSeq ?? rhs.element.firstSeq ?? 0
            if lSeq != rSeq { return lSeq < rSeq }
            return lhs.offset < rhs.offset
        }) {
            return best.element
        }
        return items.last
    }

    public var startedAt: Date? {
        for item in items {
            if let raw = item.timestamp, let parsed = Self.parseISO8601(raw) {
                return parsed
            }
        }
        return nil
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) {
            return d
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}

public enum ConversationTimelineEntry: Identifiable, Equatable, Sendable {
    case message(TimelineItem)
    case activityRun(ActivityRun)

    public var id: String {
        switch self {
        case .message(let item):
            return "msg:\(item.id)"
        case .activityRun(let run):
            return run.id
        }
    }
}

public enum ConversationTimeline {
    public static func project(_ items: [TimelineItem]) -> [ConversationTimelineEntry] {
        var entries: [ConversationTimelineEntry] = []
        var buffer: [TimelineItem] = []

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            entries.append(.activityRun(ActivityRun(items: buffer)))
            buffer.removeAll(keepingCapacity: true)
        }

        for item in items {
            switch item.role {
            case .thought, .tool:
                buffer.append(item)
            case .user, .assistant, .system:
                flushBuffer()
                entries.append(.message(item))
            }
        }
        flushBuffer()
        return entries
    }

    public static func readableStepTitle(for item: TimelineItem) -> (title: String, detail: String?) {
        if item.role == .thought {
            return ("Thinking", nil)
        }
        guard let tc = item.toolCall else {
            return ("Step", item.text.isEmpty ? nil : item.text)
        }

        let rawTitle = tc.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawName = tc.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = tc.kind?.lowercased() ?? ""
        let lowerName = rawName.lowercased()

        let extractedPath = extractPath(from: rawTitle, input: tc.rawInput)
        let extractedCmd = extractCommand(from: rawTitle, input: tc.rawInput)

        if kind == "read" || lowerName.contains("read") || lowerName.contains("view") || rawTitle.hasPrefix("File ") {
            if let path = extractedPath {
                let name = URL(fileURLWithPath: path).lastPathComponent
                let display = name.isEmpty ? path : name
                return ("Read \(display)", path)
            }
            return (rawTitle.isEmpty ? "Read file" : rawTitle, nil)
        }

        if kind == "edit" || kind == "write" || lowerName.contains("edit") || lowerName.contains("write") || lowerName.contains("replace") {
            if let path = extractedPath {
                let name = URL(fileURLWithPath: path).lastPathComponent
                let display = name.isEmpty ? path : name
                return ("Edit \(display)", path)
            }
            return (rawTitle.isEmpty ? "Edit file" : rawTitle, nil)
        }

        if kind == "execute" || lowerName.contains("command") || lowerName.contains("bash") || lowerName.contains("shell") || lowerName.contains("exec") {
            if let cmd = extractedCmd {
                return ("Run command", cmd)
            }
            return (rawTitle.isEmpty ? "Run command" : "Run command", rawTitle.isEmpty ? nil : rawTitle)
        }

        if kind == "search" || lowerName.contains("search") || lowerName.contains("grep") || lowerName.contains("find") || lowerName.contains("glob") {
            let detail = !rawTitle.isEmpty ? rawTitle : extractedPath
            return ("Search", detail)
        }

        if !rawTitle.isEmpty {
            return (rawTitle, (rawName.isEmpty || rawName == rawTitle) ? nil : rawName)
        }
        return (rawName.isEmpty ? "Tool call" : rawName, nil)
    }

    private static func extractPath(from title: String, input: JSONValue?) -> String? {
        if title.hasPrefix("File ") {
            let trimmed = String(title.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let obj = input?.objectValue {
            for key in ["path", "file_path", "filePath", "TargetFile", "AbsolutePath", "Path"] {
                if let val = obj[key]?.stringValue, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return val.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        if !title.isEmpty && (title.contains("/") || title.contains(".")) && !title.contains(" ") {
            return title
        }
        return nil
    }

    private static func extractCommand(from title: String, input: JSONValue?) -> String? {
        if let obj = input?.objectValue {
            for key in ["command", "CommandLine", "cmd"] {
                if let val = obj[key]?.stringValue, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return val.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return title.isEmpty ? nil : title
    }
}
