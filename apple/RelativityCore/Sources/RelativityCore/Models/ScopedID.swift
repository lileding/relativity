import Foundation

/// Globally unique session identifier scoped to a specific peer host.
public struct ScopedSessionID: Hashable, Codable, Sendable {
    public let hostId: String
    public let sessionId: String

    public init(hostId: String, sessionId: String) {
        self.hostId = hostId
        self.sessionId = sessionId
    }

    public var storageKey: String {
        "\(hostId)::\(sessionId)"
    }
}

/// Globally unique approval identifier scoped to a specific peer host.
public struct ScopedApprovalID: Hashable, Codable, Sendable {
    public let hostId: String
    public let approvalId: String

    public init(hostId: String, approvalId: String) {
        self.hostId = hostId
        self.approvalId = approvalId
    }
}
