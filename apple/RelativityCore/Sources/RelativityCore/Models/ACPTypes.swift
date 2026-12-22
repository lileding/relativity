import Foundation

/// JSON-RPC 2.0 identifier supporting both integer and string IDs.
public enum RpcId: Codable, Sendable, Equatable, Hashable {
    case int(Int64)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "RpcId must be an Int64 or String"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let i): try container.encode(i)
        case .string(let s): try container.encode(s)
        }
    }
}

public struct RpcError: Codable, Sendable, Equatable, Error {
    public let code: Int64
    public let message: String
    public let data: JSONValue?

    public init(code: Int64, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct JsonRpcRequest: Codable, Sendable, Equatable {
    public let jsonrpc: String
    public let id: RpcId
    public let method: String
    public let params: JSONValue?

    public init(id: RpcId, method: String, params: JSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct JsonRpcResponse: Codable, Sendable, Equatable {
    public let jsonrpc: String
    public let id: RpcId
    public let result: JSONValue?
    public let error: RpcError?

    public init(id: RpcId, result: JSONValue? = nil, error: RpcError? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = error
    }
}

public struct JsonRpcNotification: Codable, Sendable, Equatable {
    public let jsonrpc: String
    public let method: String
    public let params: JSONValue?

    public init(method: String, params: JSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.method = method
        self.params = params
    }
}

public enum JsonRpcIncomingMessage: Sendable, Equatable {
    case request(JsonRpcRequest)
    case response(JsonRpcResponse)
    case notification(JsonRpcNotification)
}

public struct ConfigOptionChoice: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { value }
    public let value: String
    public let name: String
    public let description: String?

    public init(value: String, name: String, description: String? = nil) {
        self.value = value
        self.name = name
        self.description = description
    }
}

public struct ConfigOption: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let category: String?
    public let type: String
    public var currentValue: String
    public let options: [ConfigOptionChoice]

    public init(
        id: String,
        name: String,
        category: String? = nil,
        type: String = "select",
        currentValue: String,
        options: [ConfigOptionChoice]
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.type = type
        self.currentValue = currentValue
        self.options = options
    }
}

public struct PromptAttachment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let filename: String
    public let mimeType: String
    public let data: Data
    public let isImage: Bool

    public init(
        id: UUID = UUID(),
        filename: String,
        mimeType: String,
        data: Data,
        isImage: Bool
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
        self.isImage = isImage
    }
}

/// Mutually exclusive classification of session `ConfigOption` entries into
/// Model, Thinking Intensity, and Execution Mode slots.
public struct ComposerConfigClassification: Equatable, Sendable {
    public let model: ConfigOption?
    public let thought: ConfigOption?
    public let mode: ConfigOption?

    public init(model: ConfigOption?, thought: ConfigOption?, mode: ConfigOption?) {
        self.model = model
        self.thought = thought
        self.mode = mode
    }

    public static func classify(_ options: [ConfigOption]?) -> ComposerConfigClassification {
        guard let options, !options.isEmpty else {
            return ComposerConfigClassification(model: nil, thought: nil, mode: nil)
        }

        enum Slot { case model, thought, mode }

        let modelCats: Set<String> = ["model"]
        let thoughtCats: Set<String> = ["thought_level", "thinking_level", "reasoning_effort", "effort", "thought"]
        let modeCats: Set<String> = ["mode", "permission_mode", "approval_mode"]

        let modelNames: Set<String> = ["model"]
        let thoughtNames: Set<String> = ["thinking", "thinking level", "thought level", "reasoning", "reasoning effort"]
        let modeNames: Set<String> = ["mode", "permission mode", "approval mode", "execution mode"]

        var claimed = Set<Int>()
        var model: ConfigOption?
        var thought: ConfigOption?
        var mode: ConfigOption?

        func assign(_ slot: Slot, index: Int) {
            guard !claimed.contains(index) else { return }
            switch slot {
            case .model where model == nil:
                model = options[index]
                claimed.insert(index)
            case .thought where thought == nil:
                thought = options[index]
                claimed.insert(index)
            case .mode where mode == nil:
                mode = options[index]
                claimed.insert(index)
            default:
                break
            }
        }

        // Pass 1: normalized category
        for (idx, opt) in options.enumerated() {
            guard let cat = opt.category?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !cat.isEmpty else { continue }
            if modelCats.contains(cat) { assign(.model, index: idx) }
            else if thoughtCats.contains(cat) { assign(.thought, index: idx) }
            else if modeCats.contains(cat) { assign(.mode, index: idx) }
        }

        // Pass 2: exact normalized id
        for (idx, opt) in options.enumerated() where !claimed.contains(idx) {
            let id = opt.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if modelCats.contains(id) { assign(.model, index: idx) }
            else if thoughtCats.contains(id) { assign(.thought, index: idx) }
            else if modeCats.contains(id) { assign(.mode, index: idx) }
        }

        // Pass 3: exact normalized display name aliases (never substring matches)
        for (idx, opt) in options.enumerated() where !claimed.contains(idx) {
            let name = opt.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if modelNames.contains(name) { assign(.model, index: idx) }
            else if thoughtNames.contains(name) { assign(.thought, index: idx) }
            else if modeNames.contains(name) { assign(.mode, index: idx) }
        }

        return ComposerConfigClassification(model: model, thought: thought, mode: mode)
    }
}

public struct SessionModeInfo: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?
}

public struct SessionModesState: Codable, Sendable, Equatable, Hashable {
    public var currentModeId: String
    public let availableModes: [SessionModeInfo]

    public init(currentModeId: String, availableModes: [SessionModeInfo]) {
        self.currentModeId = currentModeId
        self.availableModes = availableModes
    }
}

public struct PermissionOption: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { optionId }
    public let optionId: String
    public let name: String
    public let kind: String?

    public init(optionId: String, name: String, kind: String? = nil) {
        self.optionId = optionId
        self.name = name
        self.kind = kind
    }
}

public struct AvailableCommand: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String?
}

public enum SessionUpdateKind: Sendable, Equatable {
    case historyReplace(items: [JSONValue])
    case agentMessageChunk(text: String)
    case agentThoughtChunk(text: String)
    case userMessageChunk(text: String)
    case toolCall(
        toolCallId: String,
        name: String,
        kind: String?,
        title: String?,
        status: String,
        rawInput: JSONValue?,
        rawOutput: JSONValue?,
        diffText: String?
    )
    case toolCallUpdate(
        toolCallId: String,
        name: String?,
        kind: String?,
        title: String?,
        status: String?,
        rawInput: JSONValue?,
        rawOutput: JSONValue?,
        diffText: String?
    )
    case sessionInfoUpdate(title: String?)
    case usageUpdate(used: UInt64, size: UInt64)
    case availableCommandsUpdate([AvailableCommand])
    case plan(items: [JSONValue])
    case unknown(type: String, raw: JSONValue)
}

public struct SessionUpdateEnvelope: Sendable, Equatable {
    public let sessionId: String
    public let seq: UInt64?
    public let timestamp: String?
    public let update: SessionUpdateKind

    public static func parse(from params: JSONValue) -> SessionUpdateEnvelope? {
        guard let sessionId = params["sessionId"]?.stringValue,
              let updateObj = params["update"] else {
            return nil
        }

        let seq = params["_meta"]?["relativitySeq"]?.uInt64Value
        let ts = params["_meta"]?["ts"]?.stringValue
        let kindStr = updateObj["sessionUpdate"]?.stringValue ?? "unknown"

        let parsedUpdate: SessionUpdateKind
        switch kindStr {
        case "history_replace":
            guard let items = updateObj["items"]?.arrayValue else { return nil }
            parsedUpdate = .historyReplace(items: items)
        case "agent_message_chunk":
            let text = updateObj["content"]?["text"]?.stringValue ?? ""
            parsedUpdate = .agentMessageChunk(text: text)
        case "agent_thought_chunk":
            let text = updateObj["content"]?["text"]?.stringValue ?? ""
            parsedUpdate = .agentThoughtChunk(text: text)
        case "user_message_chunk":
            let text = updateObj["content"]?["text"]?.stringValue ?? ""
            parsedUpdate = .userMessageChunk(text: text)
        case "tool_call":
            parsedUpdate = .toolCall(
                toolCallId: updateObj["toolCallId"]?.stringValue ?? UUID().uuidString,
                name: updateObj["name"]?.stringValue ?? updateObj["title"]?.stringValue ?? "tool",
                kind: updateObj["kind"]?.stringValue,
                title: updateObj["title"]?.stringValue,
                status: updateObj["status"]?.stringValue ?? "pending",
                rawInput: updateObj["rawInput"] ?? updateObj["args"],
                rawOutput: updateObj["rawOutput"],
                diffText: extractDiffText(from: updateObj)
            )
        case "tool_call_update":
            parsedUpdate = .toolCallUpdate(
                toolCallId: updateObj["toolCallId"]?.stringValue ?? "",
                name: updateObj["name"]?.stringValue,
                kind: updateObj["kind"]?.stringValue,
                title: updateObj["title"]?.stringValue,
                status: updateObj["status"]?.stringValue,
                rawInput: updateObj["rawInput"] ?? updateObj["args"],
                rawOutput: updateObj["rawOutput"],
                diffText: extractDiffText(from: updateObj)
            )
        case "session_info_update":
            parsedUpdate = .sessionInfoUpdate(title: updateObj["title"]?.stringValue)
        case "usage_update":
            let used = updateObj["used"]?.uInt64Value ?? 0
            let size = updateObj["size"]?.uInt64Value ?? 0
            parsedUpdate = .usageUpdate(used: used, size: size)
        case "available_commands_update":
            let cmds: [AvailableCommand] = (updateObj["availableCommands"]?.arrayValue ?? []).compactMap { item in
                guard let name = item["name"]?.stringValue else { return nil }
                return AvailableCommand(name: name, description: item["description"]?.stringValue)
            }
            parsedUpdate = .availableCommandsUpdate(cmds)
        case "plan":
            parsedUpdate = .plan(items: updateObj["entries"]?.arrayValue ?? updateObj["steps"]?.arrayValue ?? [])
        default:
            parsedUpdate = .unknown(type: kindStr, raw: updateObj)
        }

        return SessionUpdateEnvelope(
            sessionId: sessionId,
            seq: seq,
            timestamp: ts,
            update: parsedUpdate
        )
    }

    private static func extractDiffText(from updateObj: JSONValue) -> String? {
        if let contentArr = updateObj["content"]?.arrayValue {
            for item in contentArr {
                if item["type"]?.stringValue == "diff",
                   let newText = item["newText"]?.stringValue {
                    return newText
                }
                if let text = item["content"]?["text"]?.stringValue,
                   text.contains("@@") || text.hasPrefix("diff --git") {
                    return text
                }
            }
        }
        return nil
    }
}
