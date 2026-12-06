import Foundation

public enum BridgeError: LocalizedError, Sendable {
    case invalidURL(String)
    case unauthorized
    case notFound
    case serverError(Int, String)
    case decodingError(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "无效的服务器地址: \(url)"
        case .unauthorized: return "Token 无效或未授权 (401)"
        case .notFound: return "资源不存在 (404)"
        case .serverError(let code, let body): return "服务器错误 (\(code)): \(body)"
        case .decodingError(let msg): return "响应解析失败: \(msg)"
        case .networkError(let msg): return "网络错误: \(msg)"
        }
    }
}

public struct BridgeConfiguration: Equatable, Sendable {
    public let baseURL: URL
    public let token: String

    public init(baseURLString: String, token: String) throws {
        var normalized = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        if !normalized.contains("://") {
            normalized = "http://\(normalized)"
        }
        guard let url = URL(string: normalized), let scheme = url.scheme, (scheme == "http" || scheme == "https"), url.host != nil else {
            throw BridgeError.invalidURL(baseURLString)
        }
        self.baseURL = url
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func webSocketURL(afterSeq: UInt64?) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = (baseURL.scheme == "https") ? "wss" : "ws"
        components.path = "/ws/v1"
        var queryItems: [URLQueryItem] = []
        if let afterSeq, afterSeq > 0 {
            queryItems.append(URLQueryItem(name: "afterSeq", value: String(afterSeq)))
        }
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.url
    }
}

public actor BridgeAPIClient {
    private let config: BridgeConfiguration
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(config: BridgeConfiguration, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let urlConfig = URLSessionConfiguration.default
            urlConfig.timeoutIntervalForRequest = 12
            urlConfig.timeoutIntervalForResource = 30
            urlConfig.waitsForConnectivity = true
            self.session = URLSession(configuration: urlConfig)
        }
    }

    public func fetchInfo() async throws -> ServerInfoResponse {
        try await request(path: "/api/v1/info", method: "GET")
    }

    public func fetchConversations() async throws -> ConversationsResponse {
        try await request(path: "/api/v1/conversations", method: "GET")
    }

    public func fetchSteps(conversationId: String, afterStep: Int64? = nil, limit: Int? = nil) async throws -> StepsResponse {
        var items: [URLQueryItem] = []
        if let afterStep {
            items.append(URLQueryItem(name: "afterStep", value: String(afterStep)))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        let encodedId = conversationId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? conversationId
        return try await request(path: "/api/v1/conversations/\(encodedId)/steps", queryItems: items, method: "GET")
    }

    public func fetchApprovals() async throws -> ApprovalsResponse {
        try await request(path: "/api/v1/approvals", method: "GET")
    }

    public func submitApprovalDecision(id: String, decision: ApprovalDecisionKind, reason: String? = nil) async throws -> ApprovalRequest {
        struct Body: Encodable {
            let decision: String
            let reason: String?
        }
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let payload = try encoder.encode(Body(decision: decision.rawValue, reason: reason))
        return try await request(path: "/api/v1/approvals/\(encodedId)/decision", method: "POST", body: payload)
    }

    public func updateRemoteApprovalSettings(enabled: Bool? = nil, requireConnectedClient: Bool? = nil, autoFallbackSeconds: UInt64? = nil) async throws -> RemoteApprovalSettings {
        struct Body: Encodable {
            let enabled: Bool?
            let requireConnectedClient: Bool?
            let autoFallbackSeconds: UInt64?
        }
        let payload = try encoder.encode(Body(enabled: enabled, requireConnectedClient: requireConnectedClient, autoFallbackSeconds: autoFallbackSeconds))
        return try await request(path: "/api/v1/settings/remote-approval", method: "POST", body: payload)
    }

    public func queueFollowUp(conversationId: String, message: String) async throws -> ConversationSummary {
        struct Body: Encodable {
            let message: String
        }
        let encodedId = conversationId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? conversationId
        let payload = try encoder.encode(Body(message: message))
        let resp: FollowUpResponse = try await request(path: "/api/v1/conversations/\(encodedId)/followup", method: "POST", body: payload)
        return resp.conversation
    }

    public func cancelFollowUp(conversationId: String) async throws -> ConversationSummary {
        let encodedId = conversationId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? conversationId
        let resp: FollowUpResponse = try await request(path: "/api/v1/conversations/\(encodedId)/followup", method: "DELETE")
        return resp.conversation
    }

    private func request<T: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        body: Data? = nil
    ) async throws -> T {
        guard var components = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false) else {
            throw BridgeError.invalidURL(config.baseURL.absoluteString)
        }
        components.path = path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else {
            throw BridgeError.invalidURL(path)
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw BridgeError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw BridgeError.networkError("无效响应类型")
        }

        switch http.statusCode {
        case 200...299:
            do {
                return try decoder.decode(T.self, from: data)
            } catch {
                throw BridgeError.decodingError(error.localizedDescription)
            }
        case 401:
            throw BridgeError.unauthorized
        case 404:
            throw BridgeError.notFound
        default:
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw BridgeError.serverError(http.statusCode, msg)
        }
    }
}
