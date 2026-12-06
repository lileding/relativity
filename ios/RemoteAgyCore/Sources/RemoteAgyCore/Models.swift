import Foundation

public enum RunState: String, Codable, Sendable, Equatable {
    case running
    case waitingApproval
    case idle
}

public enum StepRole: String, Codable, Sendable, Equatable {
    case user
    case assistant
    case toolResult
    case system
}

public enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .object(let o): try container.encode(o)
        case .array(let a): try container.encode(a)
        case .null: try container.encodeNil()
        }
    }

    public var prettyPrinted: String {
        switch self {
        case .string(let s):
            return s
        case .number(let n):
            if n.rounded() == n && abs(n) < Double(Int64.max) {
                return String(Int64(n))
            }
            return String(n)
        case .bool(let b):
            return b ? "true" : "false"
        case .null:
            return "null"
        case .object, .array:
            if let data = try? JSONEncoder.prettyEncoder.encode(self),
               let str = String(data: data, encoding: .utf8) {
                return str
            }
            return "\(self)"
        }
    }

    public var singleLineSummary: String {
        switch self {
        case .string(let s):
            return s
        case .object(let dict):
            if let cmd = dict["CommandLine"], case .string(let s) = cmd {
                return s
            }
            if let path = dict["Path"], case .string(let s) = path {
                return s
            }
            return dict
                .sorted(by: { $0.key < $1.key })
                .map { "\($0.key): \($0.value.singleLineSummary)" }
                .joined(separator: ", ")
        case .array(let arr):
            return "[\(arr.map(\.singleLineSummary).joined(separator: ", "))]"
        default:
            return prettyPrinted
        }
    }
}

private extension JSONEncoder {
    static let prettyEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()
}

public struct ToolCallInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name + ":" + args.singleLineSummary }
    public let name: String
    public let args: JSONValue

    public init(name: String, args: JSONValue) {
        self.name = name
        self.args = args
    }
}

public struct TranscriptStep: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt64 { stepIndex }
    public let stepIndex: UInt64
    public let role: StepRole
    public let rawType: String
    public let status: String
    public let createdAt: String
    public let model: String?
    public let content: String?
    public let thinking: String?
    public let toolCalls: [ToolCallInfo]
    public let inputTokens: UInt64?
    public let outputTokens: UInt64?
    public let cacheReadTokens: UInt64?
    public let truncated: Bool

    public init(
        stepIndex: UInt64,
        role: StepRole,
        rawType: String,
        status: String,
        createdAt: String,
        model: String? = nil,
        content: String? = nil,
        thinking: String? = nil,
        toolCalls: [ToolCallInfo] = [],
        inputTokens: UInt64? = nil,
        outputTokens: UInt64? = nil,
        cacheReadTokens: UInt64? = nil,
        truncated: Bool = false
    ) {
        self.stepIndex = stepIndex
        self.role = role
        self.rawType = rawType
        self.status = status
        self.createdAt = createdAt
        self.model = model
        self.content = content
        self.thinking = thinking
        self.toolCalls = toolCalls
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.truncated = truncated
    }
}

public struct ConversationSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let workspacePath: String?
    public let model: String?
    public var runState: RunState
    public let stepCount: UInt64
    public let lastUpdatedAt: String
    public let preview: String
    public var pendingApprovalCount: Int
    public var hasQueuedFollowUp: Bool

    public init(
        id: String,
        title: String,
        workspacePath: String? = nil,
        model: String? = nil,
        runState: RunState,
        stepCount: UInt64,
        lastUpdatedAt: String,
        preview: String,
        pendingApprovalCount: Int = 0,
        hasQueuedFollowUp: Bool = false
    ) {
        self.id = id
        self.title = title
        self.workspacePath = workspacePath
        self.model = model
        self.runState = runState
        self.stepCount = stepCount
        self.lastUpdatedAt = lastUpdatedAt
        self.preview = preview
        self.pendingApprovalCount = pendingApprovalCount
        self.hasQueuedFollowUp = hasQueuedFollowUp
    }
}

public enum ApprovalStatus: String, Codable, Sendable, Equatable {
    case pending
    case allowed
    case denied
    case fallbackDesktop
}

public struct ApprovalRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let conversationId: String
    public let stepIdx: UInt64?
    public let toolCallId: String
    public let toolName: String
    public let toolArgs: JSONValue
    public let cwd: String?
    public let createdAt: String
    public let expiresAt: String
    public var status: ApprovalStatus
}

public struct RemoteApprovalSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var requireConnectedClient: Bool
    public var autoFallbackSeconds: UInt64

    public init(
        enabled: Bool = true,
        requireConnectedClient: Bool = true,
        autoFallbackSeconds: UInt64 = 50
    ) {
        self.enabled = enabled
        self.requireConnectedClient = requireConnectedClient
        self.autoFallbackSeconds = autoFallbackSeconds
    }
}

public struct ServerInfoResponse: Codable, Sendable {
    public let serverVersion: String
    public let hostName: String
    public let latestSeq: UInt64
    public let connectedClients: Int
    public let settings: RemoteApprovalSettings
}

public struct ConversationsResponse: Codable, Sendable {
    public let conversations: [ConversationSummary]
    public let latestSeq: UInt64
}

public struct StepsResponse: Codable, Sendable {
    public let conversationId: String
    public let steps: [TranscriptStep]
    public let latestSeq: UInt64
}

public struct ApprovalsResponse: Codable, Sendable {
    public let approvals: [ApprovalRequest]
    public let latestSeq: UInt64
}

public struct FollowUpResponse: Codable, Sendable {
    public let conversation: ConversationSummary
}

public struct SequencedEvent: Codable, Sendable {
    public let seq: UInt64
    public let timestamp: String
    public let event: ServerEvent
}

public enum ServerEvent: Codable, Sendable {
    case hello(serverVersion: String, hostName: String, latestSeq: UInt64, settings: RemoteApprovalSettings)
    case resyncRequired(latestSeq: UInt64)
    case conversationUpdated(conversation: ConversationSummary)
    case stepsAppended(conversationId: String, steps: [TranscriptStep])
    case approvalRequested(approval: ApprovalRequest)
    case approvalResolved(approvalId: String, conversationId: String, status: ApprovalStatus, reason: String?)
    case hookActivity(conversationId: String, hookEvent: String, toolName: String?)
    case settingsUpdated(settings: RemoteApprovalSettings)
    case pong(latestSeq: UInt64)

    enum CodingKeys: String, CodingKey {
        case type
        case serverVersion, hostName, latestSeq, settings
        case conversation
        case conversationId, steps
        case approval
        case approvalId, status, reason
        case hookEvent, toolName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "hello":
            self = .hello(
                serverVersion: try c.decode(String.self, forKey: .serverVersion),
                hostName: try c.decode(String.self, forKey: .hostName),
                latestSeq: try c.decode(UInt64.self, forKey: .latestSeq),
                settings: try c.decode(RemoteApprovalSettings.self, forKey: .settings)
            )
        case "resyncRequired":
            self = .resyncRequired(latestSeq: try c.decode(UInt64.self, forKey: .latestSeq))
        case "conversationUpdated":
            self = .conversationUpdated(conversation: try c.decode(ConversationSummary.self, forKey: .conversation))
        case "stepsAppended":
            self = .stepsAppended(
                conversationId: try c.decode(String.self, forKey: .conversationId),
                steps: try c.decode([TranscriptStep].self, forKey: .steps)
            )
        case "approvalRequested":
            self = .approvalRequested(approval: try c.decode(ApprovalRequest.self, forKey: .approval))
        case "approvalResolved":
            self = .approvalResolved(
                approvalId: try c.decode(String.self, forKey: .approvalId),
                conversationId: try c.decode(String.self, forKey: .conversationId),
                status: try c.decode(ApprovalStatus.self, forKey: .status),
                reason: try c.decodeIfPresent(String.self, forKey: .reason)
            )
        case "hookActivity":
            self = .hookActivity(
                conversationId: try c.decode(String.self, forKey: .conversationId),
                hookEvent: try c.decode(String.self, forKey: .hookEvent),
                toolName: try c.decodeIfPresent(String.self, forKey: .toolName)
            )
        case "settingsUpdated":
            self = .settingsUpdated(settings: try c.decode(RemoteApprovalSettings.self, forKey: .settings))
        case "pong":
            self = .pong(latestSeq: try c.decode(UInt64.self, forKey: .latestSeq))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown ServerEvent type: \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let serverVersion, let hostName, let latestSeq, let settings):
            try c.encode("hello", forKey: .type)
            try c.encode(serverVersion, forKey: .serverVersion)
            try c.encode(hostName, forKey: .hostName)
            try c.encode(latestSeq, forKey: .latestSeq)
            try c.encode(settings, forKey: .settings)
        case .resyncRequired(let latestSeq):
            try c.encode("resyncRequired", forKey: .type)
            try c.encode(latestSeq, forKey: .latestSeq)
        case .conversationUpdated(let conversation):
            try c.encode("conversationUpdated", forKey: .type)
            try c.encode(conversation, forKey: .conversation)
        case .stepsAppended(let conversationId, let steps):
            try c.encode("stepsAppended", forKey: .type)
            try c.encode(conversationId, forKey: .conversationId)
            try c.encode(steps, forKey: .steps)
        case .approvalRequested(let approval):
            try c.encode("approvalRequested", forKey: .type)
            try c.encode(approval, forKey: .approval)
        case .approvalResolved(let approvalId, let conversationId, let status, let reason):
            try c.encode("approvalResolved", forKey: .type)
            try c.encode(approvalId, forKey: .approvalId)
            try c.encode(conversationId, forKey: .conversationId)
            try c.encode(status, forKey: .status)
            try c.encodeIfPresent(reason, forKey: .reason)
        case .hookActivity(let conversationId, let hookEvent, let toolName):
            try c.encode("hookActivity", forKey: .type)
            try c.encode(conversationId, forKey: .conversationId)
            try c.encode(hookEvent, forKey: .hookEvent)
            try c.encodeIfPresent(toolName, forKey: .toolName)
        case .settingsUpdated(let settings):
            try c.encode("settingsUpdated", forKey: .type)
            try c.encode(settings, forKey: .settings)
        case .pong(let latestSeq):
            try c.encode("pong", forKey: .type)
            try c.encode(latestSeq, forKey: .latestSeq)
        }
    }
}

public struct PairingPayload: Equatable, Sendable {
    public let serverURL: String
    public let token: String

    public init(serverURL: String, token: String) {
        self.serverURL = serverURL
        self.token = token
    }

    public static func parse(from raw: String) -> PairingPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme == "remoteagy",
              components.host == "pair",
              let items = components.queryItems,
              let url = items.first(where: { $0.name == "url" })?.value,
              let token = items.first(where: { $0.name == "token" })?.value,
              !url.isEmpty,
              !token.isEmpty else {
            return nil
        }
        return PairingPayload(serverURL: url, token: token)
    }
}

public enum ConnectionStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case error(String)

    public var label: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        case .reconnecting(let attempt): return "重连中 (#\(attempt))"
        case .error(let msg): return "异常: \(msg)"
        }
    }
}

public enum ApprovalDecisionKind: String, Sendable {
    case allow
    case deny
    case ask
}
