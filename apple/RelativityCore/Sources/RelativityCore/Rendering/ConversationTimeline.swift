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
    public let isCodex: Bool

    public init(
        toolCallId: String,
        status: String,
        questions: [AskQuestionItem],
        isResolved: Bool,
        isCodex: Bool = false
    ) {
        self.id = toolCallId
        self.toolCallId = toolCallId
        self.status = status
        self.questions = questions
        self.isResolved = isResolved
        self.isCodex = isCodex
    }
}

private struct CodexReply: Codable {
    let questionItemId: String
    let question: String
    let answer: String

    static let opening = "<send_user_message_question_reply>"
    static let closing = "</send_user_message_question_reply>"

    // A reply can arrive in another turn or on another history page.
    static func decode(_ text: String) -> (call: String, rows: [CodexReply])? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.hasPrefix(opening), body.hasSuffix(closing) else { return nil }
        let payload = body.dropFirst(opening.count).dropLast(closing.count)
        let decoder = JSONDecoder()
        do {
            let rows = try decoder.decode([CodexReply].self, from: Data(payload.utf8))
            var call: String?
            for (index, row) in rows.enumerated() {
                let key = try decoder.decode([JSONValue].self, from: Data(row.questionItemId.utf8))
                guard key.count == 3, key[0] == .string("request_user_input_async"),
                    let id = key[1].stringValue, !id.isEmpty, call == nil || call == id,
                    key[2] == .number(Double(index))
                else { return nil }
                call = id
            }
            guard let call else { return nil }
            return (call, rows)
        } catch {
            // Preserve literal user text when the envelope does not match the protocol.
            return nil
        }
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

    public static func codexReply(prompt: AskQuestionPrompt, answers: [Int: Answer], custom: [Int: String]) throws
        -> String
    {
        let encoder = JSONEncoder()
        let rows = try prompt.questions.map { question in
            let index = question.index
            let key: [JSONValue] = [
                .string("request_user_input_async"), .string(prompt.toolCallId), .number(Double(index)),
            ]
            let parts = answerParts(for: question, answer: answers[index], custom: custom[index]) { $0.rawText }
            return CodexReply(
                questionItemId: String(decoding: try encoder.encode(key), as: UTF8.self),
                question: question.question, answer: parts.joined(separator: "\n"))
        }
        let payload = String(decoding: try encoder.encode(rows), as: UTF8.self)
        return "\(CodexReply.opening)\n\(payload)\n\(CodexReply.closing)"
    }

    private static func answerParts(
        for question: AskQuestionItem, answer: Answer?, custom: String?, label: (AskQuestionOption) -> String
    ) -> [String] {
        guard answer?.skipped != true else { return [] }
        let text = custom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !question.isMultiSelect && !text.isEmpty { return [text] }
        let selected = answer?.selectedIndices ?? []
        var parts = question.options.filter { selected.contains($0.index) }.map(label)
        if !text.isEmpty { parts.append(text) }
        return parts
    }

    public static func format(
        prompt: AskQuestionPrompt, answers: [Int: Answer], custom: [Int: String] = [:]
    ) -> String {
        let single = prompt.questions.count == 1
        return prompt.questions.enumerated().map { offset, question in
            let parts = answerParts(for: question, answer: answers[question.index], custom: custom[question.index]) {
                "[\($0.index + 1)] \($0.rawText)"
            }
            let answer = parts.isEmpty ? "Skipped" : parts.joined(separator: single ? "\n" : "; ")
            return single ? answer : "\(offset + 1). \(question.question)\n   Answer: \(answer)"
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
    static func pendingQuestions(in items: [TimelineItem]) -> [AskQuestionPrompt] {
        let candidates = items.filter(\.affectsQuestions)
        guard candidates.contains(where: { $0.role != .user }) else { return [] }
        let start =
            candidates.lastIndex {
                $0.role == .user && CodexReply.decode($0.text) == nil
            }.map { $0 + 1 } ?? 0
        return project(Array(candidates.dropFirst(start))).compactMap {
            guard case .questionPrompt(let prompt) = $0, !prompt.isResolved else { return nil }
            return prompt
        }
    }

    public static func project(_ items: [TimelineItem]) -> [ConversationTimelineEntry] {
        var entries: [ConversationTimelineEntry] = []
        var buffer: [TimelineItem] = []

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            entries.append(.activityRun(ActivityRun(items: buffer)))
            buffer.removeAll(keepingCapacity: true)
        }

        var replies: [String: [CodexReply]] = [:]
        var cleanAnswers: [String: String] = [:]
        for item in items where item.role == .user && item.text.contains("<send_user_message_question_reply>") {
            guard let reply = CodexReply.decode(item.text) else { continue }
            replies[reply.call] = reply.rows
            cleanAnswers[item.id] = reply.rows.map { row in
                let answer = row.answer.isEmpty ? "Skipped" : row.answer
                return reply.rows.count == 1 ? answer : "\(row.question)\n\(answer)"
            }.joined(separator: "\n\n")
        }

        var idx = 0
        while idx < items.count {
            var item = items[idx]
            if let answer = cleanAnswers[item.id] { item.text = answer }
            if item.role == .assistant, let call = item.itemId,
                let questions = item.questions
                    ?? replies[call]?.map({
                        TimelineItem.CodexQuestion(title: $0.question, options: nil)
                    }),
                !questions.isEmpty
            {
                flushBuffer()
                let resolved = replies[call] != nil
                let prompts = questions.enumerated().map { index, question in
                    AskQuestionItem(
                        index: index, question: question.title,
                        options: (question.options ?? []).enumerated().map {
                            AskQuestionOption(index: $0, rawText: $1)
                        },
                        isMultiSelect: question.isMultiSelect ?? question.snakeCaseMultiSelect ?? false)
                }
                let prompt = AskQuestionPrompt(
                    toolCallId: call, status: resolved ? "completed" : "pending",
                    questions: prompts, isResolved: resolved, isCodex: true)
                entries.append(.questionPrompt(prompt))
                idx += 1
                continue
            }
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
