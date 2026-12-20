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
    private let timelineQueue = DispatchQueue(label: "RelativityCache.timelines", qos: .userInitiated)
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
        timelineQueue.sync {
            writeTimeline(CachedSessionPayload(lastAppliedSeq: lastAppliedSeq, items: items), for: sessionId)
        }
    }

    func enqueueTimeline(_ items: [TimelineItem], lastAppliedSeq: UInt64, for sessionId: ScopedSessionID) {
        let payload = CachedSessionPayload(lastAppliedSeq: lastAppliedSeq, items: items)
        timelineQueue.async { self.writeTimeline(payload, for: sessionId) }
    }

    private func writeTimeline(_ payload: CachedSessionPayload, for sessionId: ScopedSessionID) {
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: timelineFile(for: sessionId), options: .atomic)
        } catch {
            NSLog("Could not persist timeline: %@", error.localizedDescription)
        }
    }

    public func loadTimeline(for sessionId: ScopedSessionID) -> CachedSessionPayload? {
        timelineQueue.sync { decodeTimeline(for: sessionId) }
    }

    func readTimeline(for sessionId: ScopedSessionID) async -> CachedSessionPayload? {
        await withCheckedContinuation { continuation in
            timelineQueue.async {
                continuation.resume(returning: self.decodeTimeline(for: sessionId))
            }
        }
    }

    private func decodeTimeline(for sessionId: ScopedSessionID) -> CachedSessionPayload? {
        do {
            let data = try Data(contentsOf: timelineFile(for: sessionId))
            return try JSONDecoder().decode(CachedSessionPayload.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            NSLog("Could not read timeline: %@", error.localizedDescription)
            return nil
        }
    }

    public func deleteTimeline(for sessionId: ScopedSessionID) {
        timelineQueue.sync {
            do {
                try FileManager.default.removeItem(at: timelineFile(for: sessionId))
            } catch CocoaError.fileNoSuchFile {
                // The timeline was never cached.
            } catch {
                NSLog("Could not delete timeline: %@", error.localizedDescription)
            }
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
