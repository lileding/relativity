import Foundation

public enum HostAccentColor: String, Codable, Sendable, CaseIterable, Equatable {
    case blue
    case indigo
    case teal
    case green
    case orange
    case pink
    case purple
}

/// Persisted host profile synchronized via iCloud Keychain (manifest without secret token).
public struct HostProfile: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public var displayName: String
    public var endpointURL: String
    public var accentColor: HostAccentColor
    public var sortOrder: Int
    public var isEnabled: Bool
    public var updatedAt: Date
    public var deletedAt: Date?

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        displayName: String,
        endpointURL: String,
        accentColor: HostAccentColor = .blue,
        sortOrder: Int = 0,
        isEnabled: Bool = true,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.endpointURL = endpointURL
        self.accentColor = accentColor
        self.sortOrder = sortOrder
        self.isEnabled = isEnabled
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    public var webSocketURL: URL? {
        let trimmed = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var comps = URLComponents(string: trimmed) else {
            return nil
        }
        if comps.scheme == "http" {
            comps.scheme = "ws"
        } else if comps.scheme == "https" {
            comps.scheme = "wss"
        }
        if comps.path.isEmpty || comps.path == "/" {
            comps.path = "/ws/v2"
        }
        return comps.url
    }
}

/// Parsed representation of `relativity://pair?v=2&id=...&name=...&url=...&token=...`.
public struct PairingPayload: Equatable, Sendable {
    public let version: Int
    public let hostId: String
    public let name: String
    public let endpointURL: String
    public let token: String

    public init(version: Int, hostId: String, name: String, endpointURL: String, token: String) {
        self.version = version
        self.hostId = hostId
        self.name = name
        self.endpointURL = endpointURL
        self.token = token
    }

    public static func parse(_ raw: String) -> PairingPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "relativity",
              comps.host?.lowercased() == "pair",
              let items = comps.queryItems else {
            return nil
        }
        func item(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        guard let id = item("id"), !id.isEmpty,
              let url = item("url"), !url.isEmpty,
              let token = item("token"), !token.isEmpty else {
            return nil
        }
        let version = item("v").flatMap(Int.init) ?? 2
        let name = item("name").flatMap { $0.isEmpty ? nil : $0 } ?? "Relativity-Host"
        return PairingPayload(
            version: version,
            hostId: id,
            name: name,
            endpointURL: url,
            token: token
        )
    }
}

public enum HostConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case unauthorized
    case error(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

public struct HarnessSpec: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let command: String
    public let args: [String]
    public let available: Bool
    public let version: String?

    public init(
        id: String,
        name: String,
        command: String,
        args: [String] = [],
        available: Bool = true,
        version: String? = nil
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.args = args
        self.available = available
        self.version = version
    }
}

public struct HostInfo: Codable, Sendable, Equatable {
    public let hostId: String
    public let hostName: String
    public let daemonVersion: String
    public let os: String
    public let arch: String
    public let connectedClients: Int
    public let harnesses: [HarnessSpec]
    public let workspaceRoots: [String]
    public let scratchDir: String
}
