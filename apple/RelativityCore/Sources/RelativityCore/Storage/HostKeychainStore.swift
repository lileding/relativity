import Foundation
import Security

public protocol KeyValueSecretBackend: Sendable {
    func read(account: String) -> Data?
    func write(_ data: Data, account: String) throws
    func delete(account: String)
}

public enum SecretStoreError: Error, LocalizedError, Sendable {
    case osStatus(OSStatus)
    case encodingFailed
    case invalidBundle

    public var errorDescription: String? {
        switch self {
        case .osStatus(let status):
            return "Keychain error (\(status))"
        case .encodingFailed:
            return "Failed to encode keychain payload"
        case .invalidBundle:
            return "Invalid cluster pairing bundle"
        }
    }
}

/// Thread-safe in-memory backend for unit and integration tests.
public final class InMemorySecretBackend: KeyValueSecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func read(account: String) -> Data? {
        lock.withLock { storage[account] }
    }

    public func write(_ data: Data, account: String) throws {
        lock.withLock { storage[account] = data }
    }

    public func delete(account: String) {
        _ = lock.withLock { storage.removeValue(forKey: account) }
    }
}

/// iCloud-synchronized Keychain backend (`kSecAttrSynchronizable = true`),
/// with automatic fallback to local non-synchronizable Keychain when iCloud
/// Keychain entitlements are absent (e.g., free Personal Team builds).
public final class AppleKeychainBackend: KeyValueSecretBackend, @unchecked Sendable {
    private let service: String
    private let accessGroup: String?
    private let synchronizable: Bool

    public init(
        service: String = "dev.relativity.hosts",
        accessGroup: String? = nil,
        synchronizable: Bool = true
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
    }

    private func baseQuery(account: String, sync: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        if sync {
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue as Any
        }
        return query
    }

    private func readItem(account: String, sync: Bool) -> Data? {
        var query = baseQuery(account: account, sync: sync)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func writeItem(_ data: Data, account: String, sync: Bool) -> OSStatus {
        let query = baseQuery(account: account, sync: sync)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return status
    }

    private func deleteItem(account: String, sync: Bool) {
        let query = baseQuery(account: account, sync: sync)
        SecItemDelete(query as CFDictionary)
    }

    public func read(account: String) -> Data? {
        if synchronizable {
            if let synced = readItem(account: account, sync: true) {
                return synced
            }
        }
        return readItem(account: account, sync: false)
    }

    public func write(_ data: Data, account: String) throws {
        if synchronizable {
            let status = writeItem(data, account: account, sync: true)
            if status == errSecSuccess {
                return
            }
            if status == errSecMissingEntitlement || status == errSecUnimplemented || status == errSecParam {
                let fallbackStatus = writeItem(data, account: account, sync: false)
                guard fallbackStatus == errSecSuccess else {
                    throw SecretStoreError.osStatus(fallbackStatus)
                }
                return
            }
            throw SecretStoreError.osStatus(status)
        }

        let status = writeItem(data, account: account, sync: false)
        guard status == errSecSuccess else {
            throw SecretStoreError.osStatus(status)
        }
    }

    public func delete(account: String) {
        if synchronizable {
            deleteItem(account: account, sync: true)
        }
        deleteItem(account: account, sync: false)
    }
}

public struct ClusterExportEntry: Codable, Sendable, Equatable {
    public let profile: HostProfile
    public let token: String
}

public struct ClusterExportBundle: Codable, Sendable, Equatable {
    public let version: Int
    public let exportedAt: Date
    public let entries: [ClusterExportEntry]
}

/// Manages host manifest and per-host bearer tokens with 30-day tombstone merge semantics.
public final class HostKeychainStore: @unchecked Sendable {
    private static let manifestAccount = "hosts.manifest.v2"
    private static let tokenPrefix = "token."
    private static let tombstoneRetention: TimeInterval = 30 * 24 * 60 * 60

    private let backend: any KeyValueSecretBackend
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(backend: any KeyValueSecretBackend = AppleKeychainBackend()) {
        self.backend = backend
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func loadActiveHosts(now: Date = Date()) -> [HostProfile] {
        loadManifest(now: now)
            .filter { !$0.isDeleted }
            .sorted {
                if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
    }

    public func loadManifest(now: Date = Date()) -> [HostProfile] {
        lock.withLock {
            guard let data = backend.read(account: Self.manifestAccount),
                  let decoded = try? decoder.decode([HostProfile].self, from: data) else {
                return []
            }
            return pruneOldTombstones(decoded, now: now)
        }
    }

    public func token(for hostId: String) -> String? {
        lock.withLock {
            guard let data = backend.read(account: Self.tokenPrefix + hostId),
                  let token = String(data: data, encoding: .utf8) else {
                return nil
            }
            return token
        }
    }

    public func upsertHost(_ profile: HostProfile, token: String? = nil) throws {
        try lock.withLock {
            var current = readRawManifestLocked()
            var updated = profile
            updated.deletedAt = nil
            updated.updatedAt = Date()

            if let idx = current.firstIndex(where: { $0.id == updated.id }) {
                current[idx] = updated
            } else {
                current.append(updated)
            }
            try writeManifestLocked(current)

            if let token {
                guard let tokenData = token.data(using: .utf8) else {
                    throw SecretStoreError.encodingFailed
                }
                try backend.write(tokenData, account: Self.tokenPrefix + updated.id)
            }
        }
    }

    public func upsertFromPairing(_ payload: PairingPayload, accentColor: HostAccentColor = .blue) throws -> HostProfile {
        let existing = loadManifest().first(where: { $0.id == payload.hostId })
        let profile = HostProfile(
            id: payload.hostId,
            displayName: payload.name,
            endpointURL: payload.endpointURL,
            accentColor: existing?.accentColor ?? accentColor,
            sortOrder: existing?.sortOrder ?? 0,
            isEnabled: true,
            updatedAt: Date(),
            deletedAt: nil
        )
        try upsertHost(profile, token: payload.token)
        return profile
    }

    public func deleteHost(id: String, now: Date = Date()) throws {
        try lock.withLock {
            var current = readRawManifestLocked()
            if let idx = current.firstIndex(where: { $0.id == id }) {
                current[idx].deletedAt = now
                current[idx].updatedAt = now
                try writeManifestLocked(current)
            }
            backend.delete(account: Self.tokenPrefix + id)
        }
    }

    /// Merges an incoming remote manifest by `id`, preserving the newer `updatedAt` record.
    @discardableResult
    public func mergeRemoteManifest(_ incoming: [HostProfile], now: Date = Date()) throws -> [HostProfile] {
        try lock.withLock {
            var byId: [String: HostProfile] = [:]
            for item in readRawManifestLocked() {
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
            let merged = pruneOldTombstones(Array(byId.values), now: now)
            try writeManifestLocked(merged)
            return merged.filter { !$0.isDeleted }
        }
    }

    public func exportClusterBundleJSON() throws -> String {
        let active = loadActiveHosts()
        let entries = active.compactMap { host -> ClusterExportEntry? in
            guard let tok = token(for: host.id) else { return nil }
            return ClusterExportEntry(profile: host, token: tok)
        }
        let bundle = ClusterExportBundle(version: 2, exportedAt: Date(), entries: entries)
        let data = try encoder.encode(bundle)
        guard let str = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.encodingFailed
        }
        return str
    }

    @discardableResult
    public func importClusterBundleJSON(_ raw: String) throws -> [HostProfile] {
        guard let data = raw.data(using: .utf8),
              let bundle = try? decoder.decode(ClusterExportBundle.self, from: data),
              bundle.version >= 2 else {
            throw SecretStoreError.invalidBundle
        }
        var imported: [HostProfile] = []
        for entry in bundle.entries {
            try upsertHost(entry.profile, token: entry.token)
            imported.append(entry.profile)
        }
        return imported
    }

    private func readRawManifestLocked() -> [HostProfile] {
        guard let data = backend.read(account: Self.manifestAccount),
              let decoded = try? decoder.decode([HostProfile].self, from: data) else {
            return []
        }
        return decoded
    }

    private func writeManifestLocked(_ list: [HostProfile]) throws {
        let data = try encoder.encode(list)
        try backend.write(data, account: Self.manifestAccount)
    }

    private func pruneOldTombstones(_ list: [HostProfile], now: Date) -> [HostProfile] {
        list.filter { item in
            guard let deletedAt = item.deletedAt else { return true }
            return now.timeIntervalSince(deletedAt) < Self.tombstoneRetention
        }
    }
}
