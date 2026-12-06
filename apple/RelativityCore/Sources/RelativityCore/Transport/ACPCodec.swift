import Foundation

public enum ACPCodecError: Error, LocalizedError, Sendable {
    case invalidUTF8
    case encodingFailed
    case invalidResponseShape(String)

    public var errorDescription: String? {
        switch self {
        case .invalidUTF8:
            return "Invalid UTF-8 JSON-RPC frame"
        case .encodingFailed:
            return "Failed to encode JSON-RPC payload"
        case .invalidResponseShape(let detail):
            return "Unexpected RPC response shape: \(detail)"
        }
    }
}

public enum ACPCodec {
    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        return enc
    }()

    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        return dec
    }()

    public static func encodeRequest(_ request: JsonRpcRequest) throws -> String {
        let data = try encoder.encode(request)
        guard let str = String(data: data, encoding: .utf8) else {
            throw ACPCodecError.encodingFailed
        }
        return str
    }

    public static func decodeIncoming(_ text: String) throws -> JsonRpcIncomingMessage {
        guard let data = text.data(using: .utf8) else {
            throw ACPCodecError.invalidUTF8
        }
        return try decodeIncoming(data)
    }

    public static func decodeIncoming(_ data: Data) throws -> JsonRpcIncomingMessage {
        let raw = try decoder.decode(JSONValue.self, from: data)
        guard case .object(let obj) = raw else {
            throw ACPCodecError.invalidResponseShape("top-level JSON must be an object")
        }
        let hasId = obj["id"] != nil && obj["id"] != .null
        let hasMethod = obj["method"]?.stringValue != nil

        if hasId && hasMethod {
            return .request(try decoder.decode(JsonRpcRequest.self, from: data))
        } else if hasId {
            return .response(try decoder.decode(JsonRpcResponse.self, from: data))
        } else {
            return .notification(try decoder.decode(JsonRpcNotification.self, from: data))
        }
    }

    public static func decodeValue<T: Decodable>(_ type: T.Type, from json: JSONValue) throws -> T {
        let data = try encoder.encode(json)
        return try decoder.decode(T.self, from: data)
    }
}
