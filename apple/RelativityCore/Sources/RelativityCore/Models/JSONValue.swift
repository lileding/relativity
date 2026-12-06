import Foundation

/// Type-safe representation of arbitrary JSON values for ACP payloads and extensions.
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
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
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

    public subscript(key: String) -> JSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    public var stringValue: String? {
        guard case .string(let s) = self else { return nil }
        return s
    }

    public var boolValue: Bool? {
        guard case .bool(let b) = self else { return nil }
        return b
    }

    public var int64Value: Int64? {
        guard case .number(let n) = self, n.rounded() == n,
              n >= Double(Int64.min), n <= Double(Int64.max) else {
            return nil
        }
        return Int64(n)
    }

    public var uInt64Value: UInt64? {
        guard case .number(let n) = self, n >= 0, n.rounded() == n,
              n <= Double(UInt64.max) else {
            return nil
        }
        return UInt64(n)
    }

    public var arrayValue: [JSONValue]? {
        guard case .array(let a) = self else { return nil }
        return a
    }

    public var objectValue: [String: JSONValue]? {
        guard case .object(let o) = self else { return nil }
        return o
    }

    public var prettyPrinted: String {
        switch self {
        case .string(let s):
            return s
        case .number(let n):
            if n.rounded() == n, abs(n) < Double(Int64.max) {
                return String(Int64(n))
            }
            return String(n)
        case .bool(let b):
            return b ? "true" : "false"
        case .null:
            return "null"
        case .object, .array:
            if let data = try? JSONEncoder.prettySortedEncoder.encode(self),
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
            if let cmd = dict["CommandLine"]?.stringValue {
                return cmd
            }
            if let path = dict["Path"]?.stringValue ?? dict["path"]?.stringValue {
                return path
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
    static let prettySortedEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()
}
