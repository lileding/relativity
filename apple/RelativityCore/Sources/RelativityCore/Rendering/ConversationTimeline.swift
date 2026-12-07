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

public struct AskQuestionOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let index: Int
    public let rawText: String
    public let displayText: String
    public let isRecommended: Bool

    public init(index: Int, rawText: String) {
        self.id = "\(index):\(rawText)"
        self.index = index
        self.rawText = rawText
        let (display, recommended) = Self.stripRecommendedPrefix(from: rawText)
        self.displayText = display
        self.isRecommended = recommended
    }

    private static func stripRecommendedPrefix(from raw: String) -> (String, Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "(Recommended)"
        if trimmed.count >= prefix.count,
           trimmed.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame {
            let rest = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return (rest.isEmpty ? trimmed : rest, true)
        }
        return (trimmed, false)
    }
}

public struct AskQuestionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let index: Int
    public let question: String
    public let options: [AskQuestionOption]
    public let isMultiSelect: Bool

    public init(
        index: Int,
        question: String,
        options: [AskQuestionOption],
        isMultiSelect: Bool
    ) {
        self.id = "\(index):\(question)"
        self.index = index
        self.question = question
        self.options = options
        self.isMultiSelect = isMultiSelect
    }
}

public struct AskQuestionPrompt: Identifiable, Equatable, Sendable {
    public let id: String
    public let toolCallId: String
    public let status: String
    public let questions: [AskQuestionItem]
    public let isResolved: Bool

    public init(
        toolCallId: String,
        status: String,
        questions: [AskQuestionItem],
        isResolved: Bool
    ) {
        self.id = toolCallId
        self.toolCallId = toolCallId
        self.status = status
        self.questions = questions
        self.isResolved = isResolved
    }
}

public enum AskQuestionAnswerFormatter {
    public struct Answer: Equatable, Sendable {
        public let selectedIndices: [Int]
        public let skipped: Bool

        public init(selectedIndices: [Int], skipped: Bool) {
            self.selectedIndices = selectedIndices.sorted()
            self.skipped = skipped
        }
    }

    public static func format(prompt: AskQuestionPrompt, answers: [Int: Answer]) -> String {
        guard !prompt.questions.isEmpty else { return "" }
        if prompt.questions.count == 1 {
            let q = prompt.questions[0]
            guard let ans = answers[0], !ans.skipped, !ans.selectedIndices.isEmpty else {
                return "Skipped"
            }
            let lines = ans.selectedIndices
                .sorted()
                .filter { $0 >= 0 && $0 < q.options.count }
                .map { "[\($0 + 1)] \(q.options[$0].rawText)" }
            return lines.isEmpty ? "Skipped" : lines.joined(separator: "\n")
        }

        return prompt.questions.enumerated().map { idx, q in
            guard let ans = answers[idx], !ans.skipped, !ans.selectedIndices.isEmpty else {
                return "\(idx + 1). \(q.question)\n   Answer: Skipped"
            }
            let chosen = ans.selectedIndices
                .sorted()
                .filter { $0 >= 0 && $0 < q.options.count }
                .map { "[\($0 + 1)] \(q.options[$0].rawText)" }
            if chosen.isEmpty {
                return "\(idx + 1). \(q.question)\n   Answer: Skipped"
            }
            return "\(idx + 1). \(q.question)\n   Answer: \(chosen.joined(separator: "; "))"
        }.joined(separator: "\n\n")
    }
}

public enum ConversationTimelineEntry: Identifiable, Equatable, Sendable {
    case message(TimelineItem)
    case activityRun(ActivityRun)
    case questionPrompt(AskQuestionPrompt)

    public var id: String {
        switch self {
        case .message(let item):
            return "msg:\(item.id)"
        case .activityRun(let run):
            return run.id
        case .questionPrompt(let prompt):
            return "ask:\(prompt.id)"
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

        var idx = 0
        while idx < items.count {
            let item = items[idx]
            if item.role == .tool,
               let prompt = parseAskQuestion(from: item, itemIndex: idx, allItems: items) {
                flushBuffer()
                entries.append(.questionPrompt(prompt))
                if idx + 1 < items.count,
                   items[idx + 1].role == .assistant,
                   isFallbackQuestionDump(items[idx + 1].text, matching: prompt.questions) {
                    idx += 2
                    continue
                }
                idx += 1
                continue
            }

            switch item.role {
            case .thought, .tool:
                buffer.append(item)
            case .user, .assistant, .system:
                flushBuffer()
                entries.append(.message(item))
            }
            idx += 1
        }
        flushBuffer()
        return entries
    }

    private static func parseAskQuestion(
        from item: TimelineItem,
        itemIndex: Int,
        allItems: [TimelineItem]
    ) -> AskQuestionPrompt? {
        guard let tc = item.toolCall else { return nil }
        let nameLower = tc.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let titleLower = tc.title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard nameLower == "ask_question" || titleLower == "run ask_question" else {
            return nil
        }
        guard let rawQuestions = tc.rawInput?["questions"]?.arrayValue, !rawQuestions.isEmpty else {
            return nil
        }

        var parsedQuestions: [AskQuestionItem] = []
        for (qIdx, qVal) in rawQuestions.enumerated() {
            guard let obj = qVal.objectValue,
                  let qText = obj["question"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !qText.isEmpty,
                  let rawOptions = obj["options"]?.arrayValue else {
                continue
            }

            let options: [AskQuestionOption] = rawOptions.enumerated().compactMap { oIdx, optVal in
                if let str = optVal.stringValue {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : AskQuestionOption(index: oIdx, rawText: trimmed)
                }
                if let optObj = optVal.objectValue {
                    for key in ["label", "text", "title", "value"] {
                        if let str = optObj[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !str.isEmpty {
                            return AskQuestionOption(index: oIdx, rawText: str)
                        }
                    }
                }
                return nil
            }
            guard !options.isEmpty else { continue }

            let isMultiSelect: Bool = {
                if case .bool(let flag) = obj["is_multi_select"] {
                    return flag
                }
                if case .bool(let flag) = obj["isMultiSelect"] {
                    return flag
                }
                return false
            }()

            parsedQuestions.append(AskQuestionItem(
                index: qIdx,
                question: qText,
                options: options,
                isMultiSelect: isMultiSelect
            ))
        }

        guard !parsedQuestions.isEmpty else { return nil }

        let statusLower = tc.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasSubsequentUserMessage = allItems[(itemIndex + 1)...].contains { $0.role == .user }
        let isResolved = statusLower == "completed" || statusLower == "failed" || hasSubsequentUserMessage

        return AskQuestionPrompt(
            toolCallId: tc.toolCallId,
            status: tc.status,
            questions: parsedQuestions,
            isResolved: isResolved
        )
    }

    private static func isFallbackQuestionDump(
        _ text: String,
        matching questions: [AskQuestionItem]
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("- [1]") else { return false }
        return questions.allSatisfy { q in
            trimmed.contains(q.question)
        }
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
