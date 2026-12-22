import Foundation

public enum SessionRunState: String, Codable, Sendable, Equatable, Hashable {
    case idle
    case running
    case waitingApproval
    case crashed
}

public enum SessionKind: String, Codable, Sendable, Equatable, Hashable {
    case workspace
    case chat
}

public struct SessionSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { sessionId }
    public let sessionId: String
    public let harnessId: String
    public let sessionKind: SessionKind
    public let workspaceId: String?
    public var projectId: String?
    public var projectName: String?
    public let executionMode: ExecutionMode
    public let cwd: String
    public let additionalDirectories: [String]
    public let sourceRepoPath: String?
    public let worktreeBranch: String?
    public let worktreeBaseRef: String?
    public var title: String
    public var configOptions: [ConfigOption]?
    public var modes: SessionModesState?
    public var readOnly: Bool?
    public var runState: SessionRunState
    public var latestSeq: UInt64
    public var closed: Bool
    public var pendingApprovalCount: Int
    public let createdAt: String
    public var updatedAt: String
}

public struct ScopedSession: Sendable, Equatable, Identifiable, Hashable {
    public var id: ScopedSessionID {
        ScopedSessionID(hostId: hostId, sessionId: summary.sessionId)
    }
    public let hostId: String
    public var summary: SessionSummary

    public init(hostId: String, summary: SessionSummary) {
        self.hostId = hostId
        self.summary = summary
    }
}

public struct ApprovalRecordPayload: Codable, Sendable, Equatable {
    public let approvalId: String
    public let sessionId: String
    public let upstreamRpcId: JSONValue
    public let toolName: String
    public let toolCall: JSONValue
    public let options: [PermissionOption]
    public let status: String
    public let resolvedOptionId: String?
    public let resolvedBy: String?
    public let createdAt: String
    public let resolvedAt: String?
}

public struct ScopedApproval: Sendable, Equatable, Identifiable {
    public var id: ScopedApprovalID {
        ScopedApprovalID(hostId: hostId, approvalId: approvalId)
    }
    public let hostId: String
    public let approvalId: String
    public let sessionId: String
    public let toolName: String
    public let toolCall: JSONValue
    public let options: [PermissionOption]
    public let createdAt: String

    public init(
        hostId: String,
        approvalId: String,
        sessionId: String,
        toolName: String,
        toolCall: JSONValue,
        options: [PermissionOption],
        createdAt: String
    ) {
        self.hostId = hostId
        self.approvalId = approvalId
        self.sessionId = sessionId
        self.toolName = toolName
        self.toolCall = toolCall
        self.options = options
        self.createdAt = createdAt
    }

    public init(hostId: String, from record: ApprovalRecordPayload) {
        self.init(
            hostId: hostId,
            approvalId: record.approvalId,
            sessionId: record.sessionId,
            toolName: record.toolName,
            toolCall: record.toolCall,
            options: record.options,
            createdAt: record.createdAt
        )
    }
}

public enum TimelineRole: String, Codable, Sendable, Equatable {
    case user
    case assistant
    case thought
    case tool
    case system
}

public struct TimelineToolCall: Codable, Sendable, Equatable {
    public let toolCallId: String
    public var name: String
    public var kind: String?
    public var title: String?
    public var status: String
    public var rawInput: JSONValue?
    public var rawOutput: JSONValue?
    public var diffText: String?

    public init(
        toolCallId: String,
        name: String,
        kind: String? = nil,
        title: String? = nil,
        status: String,
        rawInput: JSONValue? = nil,
        rawOutput: JSONValue? = nil,
        diffText: String? = nil
    ) {
        self.toolCallId = toolCallId
        self.name = name
        self.kind = kind
        self.title = title
        self.status = status
        self.rawInput = rawInput
        self.rawOutput = rawOutput
        self.diffText = diffText
    }
}

public struct TimelineItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let role: TimelineRole
    public var text: String
    public var toolCall: TimelineToolCall?
    struct CodexQuestion: Codable, Equatable, Sendable {
        let title: String
        let options: [String]?
        var isMultiSelect: Bool?
        var snakeCaseMultiSelect: Bool?

        private enum CodingKeys: String, CodingKey {
            case title, options, isMultiSelect
            case snakeCaseMultiSelect = "is_multi_select"
        }
    }
    var questions: [CodexQuestion]?
    var affectsQuestions: Bool {
        role == .user || questions != nil || toolCall?.rawInput?["questions"] != nil
    }
    public var turnId: String?
    public var itemId: String?
    public var firstSeq: UInt64?
    public var lastSeq: UInt64?
    public var timestamp: String?
    public var position: Int?
    public var hasDetail: Bool?
    public var images: [String]?

    public init(
        id: String = UUID().uuidString,
        role: TimelineRole,
        text: String,
        toolCall: TimelineToolCall? = nil,
        firstSeq: UInt64? = nil,
        lastSeq: UInt64? = nil,
        timestamp: String? = nil,
        position: Int? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.toolCall = toolCall
        self.firstSeq = firstSeq
        self.lastSeq = lastSeq
        self.timestamp = timestamp
        self.position = position
    }
}

/// Idempotently folds streaming ACP `SessionUpdateEnvelope`s into a timeline.
public enum TimelineReducer {
    /// Applies an envelope if its `seq` is newer than `lastAppliedSeq`.
    /// Returns the new `lastAppliedSeq`.
    @discardableResult
    public static func apply(
        _ envelope: SessionUpdateEnvelope,
        to items: inout [TimelineItem],
        lastAppliedSeq: UInt64
    ) -> UInt64 {
        if let seq = envelope.seq, lastAppliedSeq > 0, seq <= lastAppliedSeq {
            return lastAppliedSeq
        }
        let nextSeq = max(lastAppliedSeq, envelope.seq ?? lastAppliedSeq)

        switch envelope.update {
        case .historyReplace(let updates):
            items.removeAll(keepingCapacity: true)
            for update in updates {
                guard update["sessionUpdate"]?.stringValue != "history_replace",
                      let replay = SessionUpdateEnvelope.parse(from: .object([
                          "sessionId": .string(envelope.sessionId), "update": update
                      ])) else { continue }
                apply(replay, to: &items, lastAppliedSeq: 0)
            }
        case .userMessageChunk(let text):
            appendOrCoalesce(role: .user, text: text, seq: envelope.seq, ts: envelope.timestamp, to: &items)
        case .agentThoughtChunk(let text):
            appendOrCoalesce(role: .thought, text: text, seq: envelope.seq, ts: envelope.timestamp, to: &items)
        case .agentMessageChunk(let text):
            appendOrCoalesce(role: .assistant, text: text, seq: envelope.seq, ts: envelope.timestamp, to: &items)
        case .toolCall(let id, let name, let kind, let title, let status, let rawInput, let rawOutput, let diffText):
            upsertToolCall(
                id: id,
                name: name,
                kind: kind,
                title: title,
                status: status,
                rawInput: rawInput,
                rawOutput: rawOutput,
                diffText: diffText,
                seq: envelope.seq,
                ts: envelope.timestamp,
                in: &items
            )
        case .toolCallUpdate(let id, let name, let kind, let title, let status, let rawInput, let rawOutput, let diffText):
            upsertToolCall(
                id: id,
                name: name,
                kind: kind,
                title: title,
                status: status,
                rawInput: rawInput,
                rawOutput: rawOutput,
                diffText: diffText,
                seq: envelope.seq,
                ts: envelope.timestamp,
                in: &items
            )
        case .sessionInfoUpdate, .usageUpdate, .availableCommandsUpdate, .plan, .unknown:
            break
        }

        return nextSeq
    }

    private static func appendOrCoalesce(
        role: TimelineRole,
        text: String,
        seq: UInt64?,
        ts: String?,
        to items: inout [TimelineItem]
    ) {
        guard !text.isEmpty else { return }
        if var last = items.last, last.role == role, last.toolCall == nil {
            last.text += text
            last.lastSeq = seq ?? last.lastSeq
            items[items.count - 1] = last
        } else {
            items.append(TimelineItem(
                role: role,
                text: text,
                firstSeq: seq,
                lastSeq: seq,
                timestamp: ts
            ))
        }
    }

    private static func upsertToolCall(
        id: String,
        name: String?,
        kind: String?,
        title: String?,
        status: String?,
        rawInput: JSONValue?,
        rawOutput: JSONValue?,
        diffText: String?,
        seq: UInt64?,
        ts: String?,
        in items: inout [TimelineItem]
    ) {
        if let idx = items.lastIndex(where: { $0.toolCall?.toolCallId == id }) {
            var item = items[idx]
            var tc = item.toolCall ?? TimelineToolCall(toolCallId: id, name: name ?? "tool", status: status ?? "in_progress")
            if let name { tc.name = name }
            if let kind { tc.kind = kind }
            if let title {
                tc.title = title
                item.text = title
            }
            if let status { tc.status = status }
            if let rawInput { tc.rawInput = rawInput }
            if let rawOutput { tc.rawOutput = rawOutput }
            if let diffText { tc.diffText = diffText }
            item.toolCall = tc
            if let seq { item.lastSeq = seq }
            items[idx] = item
        } else {
            let tc = TimelineToolCall(
                toolCallId: id,
                name: name ?? "tool",
                kind: kind,
                title: title,
                status: status ?? "in_progress",
                rawInput: rawInput,
                rawOutput: rawOutput,
                diffText: diffText
            )
            items.append(TimelineItem(
                id: "tool:\(id)",
                role: .tool,
                text: title ?? name ?? "tool",
                toolCall: tc,
                firstSeq: seq,
                lastSeq: seq,
                timestamp: ts
            ))
        }
    }
}

public struct WorktreeInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { sessionId }
    public let sessionId: String
    public let workspaceId: String?
    public let title: String
    public let worktreePath: String
    public let existsOnDisk: Bool
    public let sourceRepoPath: String
    public let branch: String?
    public let baseRef: String?
    public let isDirty: Bool
    public let dirtyFiles: [String]
    public let runState: SessionRunState
}

public struct GitDiffResponse: Codable, Sendable, Equatable {
    public let cwd: String
    public let isGitRepo: Bool
    public let branch: String?
    public let status: String
    public let diff: String
    public let truncated: Bool
}

public struct ReadFileResponse: Codable, Sendable, Equatable {
    public let path: String
    public let content: String
    public let totalLines: Int
    public let startLine: Int
    public let endLine: Int
    public let truncated: Bool
}

public struct McpServerEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let enabled: Bool
    public let transport: String
    public let target: String?
}

public struct PluginEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let enabled: Bool
    public let version: String?
    public let path: String?
    public let skills: [String]
    public let mcpServers: [String]
}

public struct SkillEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(source):\(name)" }
    public let name: String
    public let source: String
    public let path: String
    public let description: String?
}

public struct AdminInventory: Codable, Sendable, Equatable {
    public let mcpServers: [McpServerEntry]
    public let plugins: [PluginEntry]
    public let skills: [SkillEntry]
}

public struct ToggleResult: Codable, Sendable, Equatable {
    public let kind: String
    public let name: String
    public let enabled: Bool
    public let output: String
}

public struct CodexActionPage: Decodable, Sendable {
    public static func localActivity(in items: [TimelineItem]) -> Self {
        let rows = items.reversed().compactMap { item -> Row? in
            if let tool = item.toolCall {
                return Row(title: tool.title ?? tool.name, detail: tool.status, key: nil)
            }
            guard !item.text.isEmpty else { return nil }
            let prefix = item.text.prefix(200)
            let snippet = String(prefix) + (prefix.endIndex == item.text.endIndex ? "" : "…")
            return Row(title: item.role.rawValue.capitalized, detail: snippet, key: nil)
        }
        return Self(rows: rows, nextCursor: nil)
    }

    public static func localMatches(_ query: String, in items: [TimelineItem]) -> Self {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return Self(rows: [], nextCursor: nil) }
        let matches = items.reversed().compactMap { item -> Row? in
            guard let range = item.text.range(of: term, options: .caseInsensitive) else { return nil }
            let before = item.text[..<range.lowerBound]
            let after = item.text[range.upperBound...]
            let snippet = (before.count > 80 ? "…" : "") + String(before.suffix(80))
                + String(item.text[range]) + String(after.prefix(120)) + (after.count > 120 ? "…" : "")
            return Row(title: item.role.rawValue.capitalized, detail: snippet, key: nil)
        }
        return Self(rows: matches, nextCursor: nil)
    }

    public static func editAction(section: String, key: String?) -> String? {
        switch section {
        case "queue": return key == nil ? "enqueue" : "editQueued"
        case "goal": return "setGoal"
        case "search", "find", "fileSearch", "pluginSearch": return section
        case "projects": return key == nil ? "createProject" : "renameProject"
        case "sections": return key == nil ? "createSection" : "renameSection"
        default: return nil
        }
    }

    public struct Row: Decodable, Sendable {
        public let title: String
        public let detail: String
        public let key: String?
    }

    public let rows: [Row]
    public let nextCursor: String?
}
