import Foundation

public enum ExecutionMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case local
    case worktree
}

public struct WorkspaceDirectory: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { normalizedPath }
    public var path: String
    public var alias: String?

    public var normalizedPath: String {
        Self.normalizePath(path)
    }

    public var displayLabel: String {
        if let alias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alias
        }
        return URL(fileURLWithPath: normalizedPath).lastPathComponent
    }

    public init(path: String, alias: String? = nil) {
        self.path = Self.normalizePath(path)
        self.alias = alias
    }

    public static func normalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1 else { return trimmed }
        var result = trimmed
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

/// Workspace topology record synchronized via iCloud KVS. Strictly anchored to one unique Host.
public struct WorkspaceRecord: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public var hostId: String
    public var displayName: String
    public var directories: [WorkspaceDirectory]
    public var accentColor: HostAccentColor
    public var icon: String
    public var pinned: Bool
    public var sortOrder: Int
    public var defaultExecutionMode: ExecutionMode?
    public var defaultHarnessId: String?
    public var updatedAt: Date
    public var deletedAt: Date?

    public var isDeleted: Bool { deletedAt != nil }
    public var primaryPath: String? { directories.first?.normalizedPath }
    public var additionalPaths: [String] { Array(directories.dropFirst().map(\.normalizedPath)) }

    public init(
        id: String = UUID().uuidString,
        hostId: String,
        displayName: String,
        directories: [WorkspaceDirectory],
        accentColor: HostAccentColor = .blue,
        icon: String = "folder.fill",
        pinned: Bool = false,
        sortOrder: Int = 0,
        defaultExecutionMode: ExecutionMode? = nil,
        defaultHarnessId: String? = nil,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.hostId = hostId
        self.displayName = displayName
        self.directories = directories
        self.accentColor = accentColor
        self.icon = icon
        self.pinned = pinned
        self.sortOrder = sortOrder
        self.defaultExecutionMode = defaultExecutionMode
        self.defaultHarnessId = defaultHarnessId
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    public func containsDirectory(_ path: String) -> Bool {
        let target = WorkspaceDirectory.normalizePath(path)
        return directories.contains(where: { $0.normalizedPath == target })
    }
}

public struct BrowseDirectoryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isGitRepo: Bool
    public let currentBranch: String?

    public init(name: String, path: String, isGitRepo: Bool, currentBranch: String? = nil) {
        self.name = name
        self.path = path
        self.isGitRepo = isGitRepo
        self.currentBranch = currentBranch
    }
}

public struct BrowseDirectoryResponse: Codable, Sendable, Equatable {
    public let currentPath: String
    public let parentPath: String?
    public let isGitRepo: Bool
    public let currentBranch: String?
    public let roots: [String]
    public let entries: [BrowseDirectoryEntry]
}
