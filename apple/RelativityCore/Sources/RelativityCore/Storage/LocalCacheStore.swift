import Foundation

public struct CachedSessionPayload: Codable, Sendable, Equatable {
    public let lastAppliedSeq: UInt64
    public let items: [TimelineItem]

    public init(lastAppliedSeq: UInt64, items: [TimelineItem]) {
        self.lastAppliedSeq = lastAppliedSeq
        self.items = items
    }
}

/// Device-local read-only offline cache for sessions and timelines (never synchronized to iCloud).
public final class LocalCacheStore: @unchecked Sendable {
    private let rootDir: URL
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directory: URL? = nil) {
        if let directory {
            self.rootDir = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDir = base.appendingPathComponent("RelativityCache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    public func saveSessions(_ sessions: [SessionSummary], forHost hostId: String) {
        lock.withLock {
            let file = rootDir.appendingPathComponent("sessions_\(sanitize(hostId)).json")
            if let data = try? encoder.encode(sessions) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    public func loadSessions(forHost hostId: String) -> [SessionSummary] {
        lock.withLock {
            let file = rootDir.appendingPathComponent("sessions_\(sanitize(hostId)).json")
            guard let data = try? Data(contentsOf: file),
                  let decoded = try? decoder.decode([SessionSummary].self, from: data) else {
                return []
            }
            return decoded
        }
    }

    public func saveTimeline(
        _ items: [TimelineItem],
        lastAppliedSeq: UInt64,
        for sessionId: ScopedSessionID
    ) {
        lock.withLock {
            let file = timelineFile(for: sessionId)
            let payload = CachedSessionPayload(lastAppliedSeq: lastAppliedSeq, items: items)
            if let data = try? encoder.encode(payload) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    public func loadTimeline(for sessionId: ScopedSessionID) -> CachedSessionPayload? {
        lock.withLock {
            let file = timelineFile(for: sessionId)
            guard let data = try? Data(contentsOf: file),
                  let decoded = try? decoder.decode(CachedSessionPayload.self, from: data) else {
                return nil
            }
            return decoded
        }
    }

    public func deleteTimeline(for sessionId: ScopedSessionID) {
        lock.withLock {
            let file = timelineFile(for: sessionId)
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func timelineFile(for sessionId: ScopedSessionID) -> URL {
        rootDir.appendingPathComponent(
            "timeline_\(sanitize(sessionId.hostId))_\(sanitize(sessionId.sessionId)).json"
        )
    }

    private func sanitize(_ raw: String) -> String {
        raw.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }
}
