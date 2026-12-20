import Foundation

public enum WorkspaceTopologyError: Error, LocalizedError, Equatable, Sendable {
    case notFound
    case invalidName
    case emptyDirectories

    public var errorDescription: String? {
        switch self {
        case .notFound:
            return "Workspace no longer exists."
        case .invalidName:
            return "Workspace title cannot be empty."
        case .emptyDirectories:
            return "Workspace must include at least one directory."
        }
    }
}

public protocol UbiquitousKVBackend: Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
    func string(forKey key: String) -> String?
    func setString(_ value: String?, forKey key: String)
    func synchronize()
}

public final class InMemoryKVBackend: UbiquitousKVBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var dataStore: [String: Data] = [:]
    private var stringStore: [String: String] = [:]

    public init() {}

    public func data(forKey key: String) -> Data? {
        lock.withLock { dataStore[key] }
    }

    public func set(_ data: Data?, forKey key: String) {
        lock.withLock {
            if let data { dataStore[key] = data } else { dataStore.removeValue(forKey: key) }
        }
    }

    public func string(forKey key: String) -> String? {
        lock.withLock { stringStore[key] }
    }

    public func setString(_ value: String?, forKey key: String) {
        lock.withLock {
            if let value { stringStore[key] = value } else { stringStore.removeValue(forKey: key) }
        }
    }

    public func synchronize() {}
}

public final class AppleUbiquitousKVBackend: UbiquitousKVBackend, @unchecked Sendable {
    private let defaults: UserDefaults
    private let useUbiquitousStore: Bool

    public convenience init() {
        self.init(defaults: .standard, useUbiquitousStore: true)
    }

    public init(defaults: UserDefaults, useUbiquitousStore: Bool) {
        self.defaults = defaults
        self.useUbiquitousStore = useUbiquitousStore
    }

    public func data(forKey key: String) -> Data? {
        if useUbiquitousStore, let data = NSUbiquitousKeyValueStore.default.data(forKey: key) {
            return data
        }
        return defaults.data(forKey: key)
    }

    public func set(_ data: Data?, forKey key: String) {
        if let data {
            defaults.set(data, forKey: key)
            if useUbiquitousStore {
                NSUbiquitousKeyValueStore.default.set(data, forKey: key)
            }
        } else {
            defaults.removeObject(forKey: key)
            if useUbiquitousStore {
                NSUbiquitousKeyValueStore.default.removeObject(forKey: key)
            }
        }
    }

    public func string(forKey key: String) -> String? {
        if useUbiquitousStore, let value = NSUbiquitousKeyValueStore.default.string(forKey: key) {
            return value
        }
        return defaults.string(forKey: key)
    }

    public func setString(_ value: String?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
            if useUbiquitousStore {
                NSUbiquitousKeyValueStore.default.set(value, forKey: key)
            }
        } else {
            defaults.removeObject(forKey: key)
            if useUbiquitousStore {
                NSUbiquitousKeyValueStore.default.removeObject(forKey: key)
            }
        }
    }

    public func synchronize() {
        if useUbiquitousStore {
            _ = NSUbiquitousKeyValueStore.default.synchronize()
        }
    }
}

/// Synchronizes multi-directory Workspace topology and default Chat host preference via iCloud KVS.
public final class WorkspaceTopologyStore: @unchecked Sendable {
    private static let workspacesKey = "relativity.workspaces.v2"
    private static let defaultChatHostKey = "relativity.defaultChatHostId.v2"
    private static let tombstoneRetention: TimeInterval = 30 * 24 * 60 * 60

    private let backend: any UbiquitousKVBackend
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(backend: any UbiquitousKVBackend = AppleUbiquitousKVBackend()) {
        self.backend = backend
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func loadActiveWorkspaces(now: Date = Date()) -> [WorkspaceRecord] {
        loadAllRecords(now: now)
            .filter { !$0.isDeleted }
            .sorted {
                if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
                if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
    }

    public func loadAllRecords(now: Date = Date()) -> [WorkspaceRecord] {
        lock.withLock {
            readRawRecordsLocked().filter { rec in
                guard let deletedAt = rec.deletedAt else { return true }
                return now.timeIntervalSince(deletedAt) < Self.tombstoneRetention
            }
        }
    }

    public func upsertWorkspace(_ workspace: WorkspaceRecord) throws {
        try lock.withLock {
            var current = readRawRecordsLocked()
            var next = workspace
            next.deletedAt = nil
            next.updatedAt = Date()
            if let idx = current.firstIndex(where: { $0.id == next.id }) {
                current[idx] = next
            } else {
                current.append(next)
            }
            try writeRecordsLocked(current)
        }
    }

    @discardableResult
    public func updateWorkspace(
        id: String,
        displayName: String,
        directories: [WorkspaceDirectory],
        accentColor: HostAccentColor? = nil,
        now: Date = Date()
    ) throws -> WorkspaceRecord {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw WorkspaceTopologyError.invalidName
        }
        guard !directories.isEmpty else {
            throw WorkspaceTopologyError.emptyDirectories
        }
        return try lock.withLock {
            var current = readRawRecordsLocked()
            guard let idx = current.firstIndex(where: { $0.id == id && !$0.isDeleted }) else {
                throw WorkspaceTopologyError.notFound
            }
            var updated = current[idx]
            updated.displayName = trimmedName
            updated.directories = directories
            if let accentColor {
                updated.accentColor = accentColor
            }
            updated.updatedAt = now
            current[idx] = updated
            try writeRecordsLocked(current)
            return updated
        }
    }

    public func deleteWorkspace(id: String, now: Date = Date()) throws {
        try lock.withLock {
            var current = readRawRecordsLocked()
            if let idx = current.firstIndex(where: { $0.id == id }) {
                current[idx].deletedAt = now
                current[idx].updatedAt = now
                try writeRecordsLocked(current)
            }
        }
    }

    public func replaceWorkspaces(forHost hostId: String, with remote: [WorkspaceRecord]) throws {
        try lock.withLock {
            let otherHosts = readRawRecordsLocked().filter { $0.hostId != hostId }
            let normalizedRemote = remote.map { rec in
                WorkspaceRecord(
                    id: rec.id,
                    hostId: hostId,
                    displayName: rec.displayName,
                    directories: rec.directories,
                    accentColor: rec.accentColor,
                    icon: rec.icon,
                    pinned: rec.pinned,
                    sortOrder: rec.sortOrder,
                    defaultExecutionMode: rec.defaultExecutionMode,
                    defaultHarnessId: rec.defaultHarnessId,
                    updatedAt: rec.updatedAt,
                    deletedAt: rec.deletedAt
                )
            }
            try writeRecordsLocked(otherHosts + normalizedRemote)
        }
    }

    @discardableResult
    public func mergeRemoteWorkspaces(_ incoming: [WorkspaceRecord], now: Date = Date()) throws -> [WorkspaceRecord] {
        try lock.withLock {
            var byId: [String: WorkspaceRecord] = [:]
            for item in readRawRecordsLocked() {
                byId[item.id] = item
            }
            for item in incoming {
                if let existing = byId[item.id] {
                    if item.updatedAt > existing.updatedAt {
                        byId[item.id] = item
                    }
                } else {
                    byId[item.id] = item
                }
            }
            let merged = byId.values.filter { rec in
                guard let deletedAt = rec.deletedAt else { return true }
                return now.timeIntervalSince(deletedAt) < Self.tombstoneRetention
            }
            try writeRecordsLocked(Array(merged))
            return merged.filter { !$0.isDeleted }
        }
    }

    public var defaultChatHostId: String? {
        get { lock.withLock { backend.string(forKey: Self.defaultChatHostKey) } }
        set {
            lock.withLock {
                backend.setString(newValue, forKey: Self.defaultChatHostKey)
                backend.synchronize()
            }
        }
    }

    /// Resolves the target host ID for a new Global Chat, falling back to any online host if needed.
    public func resolveChatHostId(onlineHostIds: [String], allHostIds: [String]) -> String? {
        if let preferred = defaultChatHostId, onlineHostIds.contains(preferred) {
            return preferred
        }
        if let firstOnline = onlineHostIds.first {
            return firstOnline
        }
        if let preferred = defaultChatHostId, allHostIds.contains(preferred) {
            return preferred
        }
        return allHostIds.first
    }

    private func readRawRecordsLocked() -> [WorkspaceRecord] {
        guard let data = backend.data(forKey: Self.workspacesKey),
              let decoded = try? decoder.decode([WorkspaceRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private func writeRecordsLocked(_ records: [WorkspaceRecord]) throws {
        let data = try encoder.encode(records)
        backend.set(data, forKey: Self.workspacesKey)
        backend.synchronize()
    }
}

public struct GroupedWorkspace: Sendable, Equatable, Identifiable {
    public var id: String { workspace.id }
    public let workspace: WorkspaceRecord
    public let sessions: [ScopedSession]
}

public struct DiscoveredProject: Sendable, Equatable, Identifiable {
    public var id: String { "\(hostId)::\(path)" }
    public let hostId: String
    public let path: String
    public let displayName: String
    public let sessions: [ScopedSession]
}

public struct WorkspaceGroupingResult: Sendable, Equatable {
    public let attentionSessions: [ScopedSession]
    public let chatSessions: [ScopedSession]
    public let groupedWorkspaces: [GroupedWorkspace]
    public let discoveredProjects: [DiscoveredProject]
}

/// Implements the 4-tier session grouping rules defined in Section 5.3 of DESIGN.md.
public enum WorkspaceGroupingEngine {
    public static func group(
        sessions: [ScopedSession],
        workspaces: [WorkspaceRecord]
    ) -> WorkspaceGroupingResult {
        let activeWorkspaces = workspaces.filter { !$0.isDeleted }
        let workspaceById = Dictionary(uniqueKeysWithValues: activeWorkspaces.map { ($0.id, $0) })

        // The first workspace claiming a directory wins, just like the ordered scan.
        var directories: [String: [String: String]] = [:]
        for workspace in activeWorkspaces.reversed() {
            for directory in workspace.directories {
                directories[workspace.hostId, default: [:]][directory.normalizedPath] = workspace.id
            }
        }

        var attention: [ScopedSession] = []
        var chats: [ScopedSession] = []
        var byWorkspaceId: [String: [ScopedSession]] = [:]
        var discoveredMap: [String: [ScopedSession]] = [:]

        for item in sessions {
            let s = item.summary
            if s.runState == .waitingApproval || s.runState == .running {
                attention.append(item)
            }

            if s.sessionKind == .chat {
                chats.append(item)
                continue
            }

            // Tier 1: exact workspaceId match
            if let wid = s.workspaceId,
               let ws = workspaceById[wid],
               ws.hostId == item.hostId {
                byWorkspaceId[wid, default: []].append(item)
                continue
            }

            // Tier 2: worktree source directory, then tier 3: the session directory.
            if let paths = directories[item.hostId] {
                if s.executionMode == .worktree, let repo = s.sourceRepoPath,
                    let id = paths[WorkspaceDirectory.normalizePath(repo)]
                {
                    byWorkspaceId[id, default: []].append(item)
                    continue
                }
                if let id = paths[WorkspaceDirectory.normalizePath(s.cwd)] {
                    byWorkspaceId[id, default: []].append(item)
                    continue
                }
            }

            // Tier 4: unmatched workspace session goes to Discovered Projects
            let anchorPath = WorkspaceDirectory.normalizePath(s.sourceRepoPath ?? s.cwd)
            let key = "\(item.hostId)::\(anchorPath)"
            discoveredMap[key, default: []].append(item)
        }

        attention.sort { lhs, rhs in
            if lhs.summary.runState != rhs.summary.runState {
                return lhs.summary.runState == .waitingApproval
            }
            return lhs.summary.updatedAt > rhs.summary.updatedAt
        }

        chats.sort { $0.summary.updatedAt > $1.summary.updatedAt }

        let groupedWorkspaces = activeWorkspaces.map { ws in
            let list = (byWorkspaceId[ws.id] ?? []).sorted {
                $0.summary.updatedAt > $1.summary.updatedAt
            }
            return GroupedWorkspace(workspace: ws, sessions: list)
        }

        let discoveredProjects = discoveredMap.compactMap { (_, group) -> DiscoveredProject? in
            guard let first = group.first else { return nil }
            let path = WorkspaceDirectory.normalizePath(first.summary.sourceRepoPath ?? first.summary.cwd)
            let name = URL(fileURLWithPath: path).lastPathComponent
            let sorted = group.sorted { $0.summary.updatedAt > $1.summary.updatedAt }
            return DiscoveredProject(
                hostId: first.hostId,
                path: path,
                displayName: name.isEmpty ? path : name,
                sessions: sorted
            )
        }.sorted { lhs, rhs in
            let lTime = lhs.sessions.first?.summary.updatedAt ?? ""
            let rTime = rhs.sessions.first?.summary.updatedAt ?? ""
            return lTime == rTime ? lhs.id < rhs.id : lTime > rTime
        }

        return WorkspaceGroupingResult(
            attentionSessions: attention,
            chatSessions: chats,
            groupedWorkspaces: groupedWorkspaces,
            discoveredProjects: discoveredProjects
        )
    }
}
