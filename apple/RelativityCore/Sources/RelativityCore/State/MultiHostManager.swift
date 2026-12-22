import Foundation
import Observation

public struct ContextUsage: Sendable, Equatable {
    public let used: UInt64
    public let size: UInt64

    public init(used: UInt64, size: UInt64) {
        self.used = used
        self.size = size
    }
}

/// Unified @Observable state container shared across macOS, iPadOS, and iOS.
@MainActor
@Observable
public final class MultiHostManager {
    public private(set) var hosts: [HostProfile] = []
    public private(set) var hostStates: [String: HostConnectionState] = [:]
    public private(set) var hostInfos: [String: HostInfo] = [:]
    public private(set) var workspaces: [WorkspaceRecord] = []
    public private(set) var sessionsByHost: [String: [SessionSummary]] = [:]
    public private(set) var timelines: [ScopedSessionID: [TimelineItem]] = [:]
    public private(set) var historyErrors: [ScopedSessionID: String] = [:]
    public private(set) var lastSeqBySession: [ScopedSessionID: UInt64] = [:]
    public private(set) var questionDrafts: [ScopedSessionID: [QuestionDraft]] = [:]
    public private(set) var pendingApprovals: [ScopedApproval] = []
    public private(set) var availableCommands: [ScopedSessionID: [AvailableCommand]] = [:]
    public private(set) var contextUsage: [ScopedSessionID: ContextUsage] = [:]
    public private(set) var activeSessionId: ScopedSessionID?
    public private(set) var lastErrorMessage: String?

    public let keychainStore: HostKeychainStore
    public let topologyStore: WorkspaceTopologyStore
    public let cacheStore: LocalCacheStore

    private let clientLabel: String
    private let unsubscribeDelaySeconds: TimeInterval
    private var connections: [String: HostConnection] = [:]
    private var unsubscribeTasks: [ScopedSessionID: Task<Void, Never>] = [:]
    @ObservationIgnored public var readingPositions: [ScopedSessionID: (String, Double)] = [:]
    private var windows: [ScopedSessionID: HistoryWindow] = [:]
    private var paging: Set<ScopedSessionID> = []
    private var syncing: Set<ScopedSessionID> = []
    private var dirty: Set<ScopedSessionID> = []
    private var cacheTasks: [ScopedSessionID: Task<Void, Never>] = [:]
    private var isStarted = false

    public init(
        keychainStore: HostKeychainStore = HostKeychainStore(),
        topologyStore: WorkspaceTopologyStore = WorkspaceTopologyStore(),
        cacheStore: LocalCacheStore = LocalCacheStore(),
        clientLabel: String = "Apple",
        unsubscribeDelaySeconds: TimeInterval = 10
    ) {
        self.keychainStore = keychainStore
        self.topologyStore = topologyStore
        self.cacheStore = cacheStore
        self.clientLabel = clientLabel
        self.unsubscribeDelaySeconds = unsubscribeDelaySeconds
        reloadStoresFromDisk()
    }

    // MARK: - Computed Aggregations

    public var allScopedSessions: [ScopedSession] {
        hosts.flatMap { host in
            (sessionsByHost[host.id] ?? []).map { ScopedSession(hostId: host.id, summary: $0) }
        }
    }

    public var grouping: WorkspaceGroupingResult {
        WorkspaceGroupingEngine.group(sessions: allScopedSessions, workspaces: workspaces)
    }

    public var attentionSessions: [ScopedSession] { grouping.attentionSessions }
    public var chatSessions: [ScopedSession] { grouping.chatSessions }
    public var groupedWorkspaces: [GroupedWorkspace] { grouping.groupedWorkspaces }
    public var discoveredProjects: [DiscoveredProject] { grouping.discoveredProjects }

    public var onlineHostIds: [String] {
        hosts.filter { hostStates[$0.id]?.isConnected == true }.map(\.id)
    }

    public func host(for hostId: String) -> HostProfile? {
        hosts.first(where: { $0.id == hostId })
    }

    public func sessionSummary(for scopedId: ScopedSessionID) -> SessionSummary? {
        sessionsByHost[scopedId.hostId]?.first(where: { $0.sessionId == scopedId.sessionId })
    }

    public func resolvedDefaultChatHostId() -> String? {
        topologyStore.resolveChatHostId(
            onlineHostIds: onlineHostIds,
            allHostIds: hosts.map(\.id)
        )
    }

    // MARK: - Lifecycle

    public func reloadStoresFromDisk() {
        hosts = keychainStore.loadActiveHosts()
        workspaces = topologyStore.loadActiveWorkspaces()
        for host in hosts {
            if sessionsByHost[host.id] == nil {
                let cached = cacheStore.loadSessions(forHost: host.id)
                if !cached.isEmpty {
                    sessionsByHost[host.id] = cached
                }
            }
            if hostStates[host.id] == nil {
                hostStates[host.id] = .disconnected
            }
        }
    }

    public func startAll() async {
        isStarted = true
        reloadStoresFromDisk()
        for host in hosts where host.isEnabled {
            await ensureConnectionStarted(for: host)
        }
    }

    public func stopAll() async {
        isStarted = false
        for (_, task) in unsubscribeTasks {
            task.cancel()
        }
        unsubscribeTasks.removeAll()
        for (_, conn) in connections {
            await conn.stop()
        }
        connections.removeAll()
    }

    public func handleEnterBackground() async {
        for (scopedId, items) in timelines {
            let seq = lastSeqBySession[scopedId] ?? 0
            cacheStore.saveTimeline(windows[scopedId]?.tail ?? items, lastAppliedSeq: seq, for: scopedId)
        }
        if let active = activeSessionId, let conn = connections[active.hostId] {
            try? await conn.unsubscribeSession(sessionId: active.sessionId)
        }
        for (_, conn) in connections {
            await conn.stop()
        }
    }

    public func handleEnterForeground() async {
        reloadStoresFromDisk()
        guard isStarted else { return }
        for host in hosts where host.isEnabled {
            if let conn = connections[host.id] {
                await conn.start()
                await conn.reconnectNow()
            } else {
                await ensureConnectionStarted(for: host)
            }
        }
        if let active = activeSessionId {
            await openSession(active)
        }
    }

    // MARK: - Pairing & Host Management

    @discardableResult
    public func pair(uriString: String, accentColor: HostAccentColor = .blue) async throws -> HostProfile {
        guard let payload = PairingPayload.parse(uriString) else {
            throw SecretStoreError.invalidBundle
        }
        let profile = try keychainStore.upsertFromPairing(payload, accentColor: accentColor)
        reloadStoresFromDisk()
        if isStarted && profile.isEnabled {
            await ensureConnectionStarted(for: profile)
        }
        return profile
    }

    public func upsertHost(_ profile: HostProfile, token: String? = nil) async throws {
        try keychainStore.upsertHost(profile, token: token)
        reloadStoresFromDisk()
        if isStarted {
            if profile.isEnabled {
                await ensureConnectionStarted(for: profile)
            } else if let existing = connections.removeValue(forKey: profile.id) {
                await existing.stop()
                hostStates[profile.id] = .disconnected
            }
        }
    }

    public func removeHost(hostId: String) async throws {
        if let existing = connections.removeValue(forKey: hostId) {
            await existing.stop()
        }
        sessionsByHost.removeValue(forKey: hostId)
        hostStates.removeValue(forKey: hostId)
        hostInfos.removeValue(forKey: hostId)
        pendingApprovals.removeAll(where: { $0.hostId == hostId })
        try keychainStore.deleteHost(id: hostId)
        reloadStoresFromDisk()
    }

    // MARK: - Workspace Topology

    public func upsertWorkspace(_ workspace: WorkspaceRecord) throws {
        try topologyStore.upsertWorkspace(workspace)
        workspaces = topologyStore.loadActiveWorkspaces()
        pushWorkspaceUpsert(workspace)
    }

    @discardableResult
    public func updateWorkspace(
        id: String,
        displayName: String,
        directories: [WorkspaceDirectory],
        accentColor: HostAccentColor? = nil
    ) throws -> WorkspaceRecord {
        let updated = try topologyStore.updateWorkspace(
            id: id,
            displayName: displayName,
            directories: directories,
            accentColor: accentColor
        )
        workspaces = topologyStore.loadActiveWorkspaces()
        pushWorkspaceUpsert(updated)
        return updated
    }

    public func deleteWorkspace(id: String) throws {
        let hostId = workspaces.first(where: { $0.id == id })?.hostId
        try topologyStore.deleteWorkspace(id: id)
        workspaces = topologyStore.loadActiveWorkspaces()
        if let hostId, let conn = connections[hostId] {
            Task {
                _ = try? await conn.deleteWorkspace(id: id)
            }
        }
    }

    private func pushWorkspaceUpsert(_ workspace: WorkspaceRecord) {
        guard let conn = connections[workspace.hostId] else { return }
        Task {
            _ = try? await conn.upsertWorkspace(workspace)
        }
    }

    // MARK: - Two-Tier Session Subscriptions

    public func openSession(_ scopedId: ScopedSessionID) async {
        guard !Task.isCancelled else { return }
        if let previous = activeSessionId, previous != scopedId { closeActiveSession() }
        activeSessionId = scopedId
        unsubscribeTasks[scopedId]?.cancel()
        unsubscribeTasks.removeValue(forKey: scopedId)

        if timelines[scopedId] == nil {
            let payload = await cacheStore.readTimeline(for: scopedId)
            guard !Task.isCancelled, activeSessionId == scopedId else { return }
            // Live history may have arrived while the cache was decoding.
            if timelines[scopedId] == nil, let cached = payload {
                let tail = Array(cached.items.suffix(100))
                timelines[scopedId] = tail
                // Disk rows are display-only until the server supplies a generation and cursors.
                if tail.first?.position != nil {
                    lastSeqBySession[scopedId] = cached.lastAppliedSeq
                }
            }
        }

        guard let conn = connections[scopedId.hostId] else { return }
        let cursor = windows[scopedId]?.through ?? 0
        do {
            let sub = try await conn.subscribeSession(sessionId: scopedId.sessionId, afterSeq: cursor)
            for payload in sub.pendingApprovals {
                upsertApproval(ScopedApproval(hostId: scopedId.hostId, from: payload))
            }
            if sub.resyncRequired {
                timelines[scopedId] = []
                lastSeqBySession[scopedId] = 0
                if let cwd = sessionSummary(for: scopedId)?.cwd {
                    _ = try await conn.loadSession(sessionId: scopedId.sessionId, cwd: cwd)
                }
            }
        } catch {
            historyErrors[scopedId] = error.localizedDescription
            lastErrorMessage = error.localizedDescription
        }
    }

    public func closeActiveSession() {
        guard let prev = activeSessionId else { return }
        activeSessionId = nil
        unsubscribeTasks[prev]?.cancel()
        let delayNs = UInt64(max(0, unsubscribeDelaySeconds) * 1_000_000_000)
        unsubscribeTasks[prev] = Task { [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            if self.activeSessionId == prev { return }
            if let conn = self.connections[prev.hostId] {
                try? await conn.unsubscribeSession(sessionId: prev.sessionId)
            }
        }
    }

    // MARK: - Session Operations

    public func createChatSession(hostId: String? = nil, harnessId: String = "agy") async throws -> ScopedSessionID {
        guard let targetHostId = hostId ?? resolvedDefaultChatHostId(),
              let conn = connections[targetHostId] else {
            throw HostConnectionError.notConnected
        }
        let res = try await conn.createChatSession(harnessId: harnessId)
        if let summary = res.summary {
            mergeSessionSummary(summary, forHost: targetHostId)
        }
        let scoped = ScopedSessionID(hostId: targetHostId, sessionId: res.sessionId)
        await openSession(scoped)
        return scoped
    }

    public func createLocalWorkspaceSession(
        workspace: WorkspaceRecord,
        harnessId: String? = nil
    ) async throws -> ScopedSessionID {
        guard let cwd = workspace.primaryPath,
              let conn = connections[workspace.hostId] else {
            throw HostConnectionError.notConnected
        }
        let hId = harnessId ?? workspace.defaultHarnessId ?? "agy"
        let res = try await conn.createLocalWorkspaceSession(
            workspaceId: workspace.id,
            cwd: cwd,
            additionalDirectories: workspace.additionalPaths,
            harnessId: hId
        )
        if let summary = res.summary {
            mergeSessionSummary(summary, forHost: workspace.hostId)
        }
        let scoped = ScopedSessionID(hostId: workspace.hostId, sessionId: res.sessionId)
        await openSession(scoped)
        return scoped
    }

    public func createWorktreeSession(
        workspace: WorkspaceRecord,
        sourceRepoPath: String,
        baseRef: String? = nil,
        harnessId: String? = nil
    ) async throws -> ScopedSessionID {
        guard let conn = connections[workspace.hostId] else {
            throw HostConnectionError.notConnected
        }
        let hId = harnessId ?? workspace.defaultHarnessId ?? "agy"
        let res = try await conn.createWorktreeSession(
            workspaceId: workspace.id,
            sourceRepoPath: sourceRepoPath,
            baseRef: baseRef,
            harnessId: hId
        )
        if let summary = res.summary {
            mergeSessionSummary(summary, forHost: workspace.hostId)
        }
        let scoped = ScopedSessionID(hostId: workspace.hostId, sessionId: res.sessionId)
        await openSession(scoped)
        return scoped
    }

    public func sendPrompt(
        to scopedId: ScopedSessionID,
        text: String,
        attachments: [PromptAttachment] = []
    ) async throws {
        guard let conn = connections[scopedId.hostId] else {
            throw HostConnectionError.notConnected
        }
        _ = try await conn.sendPrompt(
            sessionId: scopedId.sessionId,
            text: text,
            attachments: attachments,
            harnessId: sessionSummary(for: scopedId)?.harnessId
        )
    }

    public func followExternalSession(_ id: ScopedSessionID) async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(3))
                guard activeSessionId == id, sessionSummary(for: id)?.readOnly == true,
                      let connection = connections[id.hostId] else { continue }
                _ = try await connection.call(
                    method: "x-relativity/session.refresh",
                    params: .object(["sessionId": .string(id.sessionId)]), timeoutSeconds: 120
                )
                historyErrors[id] = nil
            } catch is CancellationError {
                return
            } catch {
                historyErrors[id] = error.localizedDescription
            }
        }
    }

    public func forkSession(_ id: ScopedSessionID) async throws -> ScopedSessionID {
        guard let connection = connections[id.hostId] else { throw HostConnectionError.notConnected }
        let result = try await connection.call(
            method: "session/fork", params: .object(["sessionId": .string(id.sessionId)]),
            timeoutSeconds: 120
        )
        guard let newID = result["sessionId"]?.stringValue else { throw CocoaError(.coderReadCorrupt) }
        return ScopedSessionID(hostId: id.hostId, sessionId: newID)
    }

    public func cancelSession(_ scopedId: ScopedSessionID) async throws {
        guard let conn = connections[scopedId.hostId] else {
            throw HostConnectionError.notConnected
        }
        try await conn.cancelSession(sessionId: scopedId.sessionId)
    }

    public func closeSession(_ scopedId: ScopedSessionID) async throws {
        guard let conn = connections[scopedId.hostId] else {
            throw HostConnectionError.notConnected
        }
        try await conn.closeSession(sessionId: scopedId.sessionId)
        sessionsByHost[scopedId.hostId]?.removeAll(where: { $0.sessionId == scopedId.sessionId })
        if activeSessionId == scopedId {
            activeSessionId = nil
        }
    }

    public func renameSession(_ scopedId: ScopedSessionID, title: String) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw HostConnectionError.rpc(RpcError(code: -32602, message: "Title cannot be empty"))
        }
        guard let conn = connections[scopedId.hostId] else {
            throw HostConnectionError.notConnected
        }
        let updated = try await conn.renameSession(sessionId: scopedId.sessionId, title: trimmed)
        mergeSessionSummary(updated, forHost: scopedId.hostId)
    }

    public func deleteSession(_ scopedId: ScopedSessionID) async throws {
        guard let conn = connections[scopedId.hostId] else {
            throw HostConnectionError.notConnected
        }
        try await conn.deleteSession(sessionId: scopedId.sessionId)
        purgeLocalSession(scopedId)
    }

    private func purgeLocalSession(_ scopedId: ScopedSessionID) {
        unsubscribeTasks[scopedId]?.cancel()
        unsubscribeTasks.removeValue(forKey: scopedId)
        var list = sessionsByHost[scopedId.hostId] ?? []
        list.removeAll(where: { $0.sessionId == scopedId.sessionId })
        sessionsByHost[scopedId.hostId] = list
        cacheStore.saveSessions(list, forHost: scopedId.hostId)
        cacheTasks.removeValue(forKey: scopedId)?.cancel()
        readingPositions.removeValue(forKey: scopedId)
        questionDrafts.removeValue(forKey: scopedId)
        windows.removeValue(forKey: scopedId)
        timelines.removeValue(forKey: scopedId)
        historyErrors.removeValue(forKey: scopedId)
        lastSeqBySession.removeValue(forKey: scopedId)
        availableCommands.removeValue(forKey: scopedId)
        contextUsage.removeValue(forKey: scopedId)
        pendingApprovals.removeAll(where: { $0.hostId == scopedId.hostId && $0.sessionId == scopedId.sessionId })
        cacheStore.deleteTimeline(for: scopedId)
        if activeSessionId == scopedId {
            activeSessionId = nil
        }
    }

    public func setMode(on scopedId: ScopedSessionID, modeId: String) async throws {
        guard let conn = connections[scopedId.hostId] else {
            throw HostConnectionError.notConnected
        }
        try await conn.setMode(sessionId: scopedId.sessionId, modeId: modeId)
    }

    @discardableResult
    public func setConfigOption(
        on scopedId: ScopedSessionID,
        configId: String,
        value: String
    ) async throws -> [ConfigOption] {
        guard let conn = connections[scopedId.hostId] else {
            throw HostConnectionError.notConnected
        }
        let updated = try await conn.setConfigOption(
            sessionId: scopedId.sessionId,
            configId: configId,
            value: value
        )
        if !updated.isEmpty,
           var list = sessionsByHost[scopedId.hostId],
           let idx = list.firstIndex(where: { $0.sessionId == scopedId.sessionId }) {
            list[idx].configOptions = updated
            sessionsByHost[scopedId.hostId] = list
        }
        return updated
    }

    @discardableResult
    public func respondToApproval(
        _ approval: ScopedApproval,
        optionId: String,
        answers: [String: JSONValue] = [:]
    ) async throws -> PermissionRespondResult {
        guard let conn = connections[approval.hostId] else {
            throw HostConnectionError.notConnected
        }
        let result = try await conn.respondPermission(
            approvalId: approval.approvalId,
            sessionId: approval.sessionId,
            optionId: optionId,
            resolvedBy: clientLabel,
            answers: answers
        )
        pendingApprovals.removeAll(where: { $0.id == approval.id })
        return result
    }

    public func connection(for hostId: String) -> HostConnection? {
        connections[hostId]
    }

    // MARK: - Internal Connection Wiring

    public func cachedSeq(for scopedId: ScopedSessionID) -> UInt64 {
        lastSeqBySession[scopedId] ?? 0
    }

    private func ensureConnectionStarted(for profile: HostProfile) async {
        let token = keychainStore.token(for: profile.id) ?? ""
        if let existing = connections[profile.id] {
            await existing.updateCredentials(profile: profile, token: token)
            await existing.start()
            return
        }

        let conn = HostConnection(profile: profile, token: token) { [weak self] event in
            await self?.handleHostEvent(event)
        }
        let hostId = profile.id
        await conn.setAfterSeqProvider { [weak self] sid in
            await self?.windows[ScopedSessionID(hostId: hostId, sessionId: sid)]?.through ?? 0
        }
        connections[profile.id] = conn
        await conn.start()
    }

    private func handleHostEvent(_ event: HostEvent) {
        switch event {
        case .stateChanged(let hostId, let state):
            hostStates[hostId] = state
        case .hostInfoLoaded(let hostId, let info):
            hostInfos[hostId] = info
        case .sessionsLoaded(let hostId, let sessions, let approvals):
            let previousIds = Set((sessionsByHost[hostId] ?? []).map(\.sessionId))
            let incomingIds = Set(sessions.map(\.sessionId))
            for staleId in previousIds.subtracting(incomingIds) {
                purgeLocalSession(ScopedSessionID(hostId: hostId, sessionId: staleId))
            }
            sessionsByHost[hostId] = sessions
            cacheStore.saveSessions(sessions, forHost: hostId)
            pendingApprovals.removeAll(where: { $0.hostId == hostId })
            for ap in approvals {
                upsertApproval(ap)
            }
        case .workspacesLoaded(let hostId, let remoteWorkspaces):
            if remoteWorkspaces.isEmpty {
                let localForHost = topologyStore.loadActiveWorkspaces().filter { $0.hostId == hostId }
                if !localForHost.isEmpty, let conn = connections[hostId] {
                    Task {
                        for ws in localForHost {
                            _ = try? await conn.upsertWorkspace(ws)
                        }
                    }
                    return
                }
            }
            try? topologyStore.replaceWorkspaces(forHost: hostId, with: remoteWorkspaces)
            workspaces = topologyStore.loadActiveWorkspaces()
        case .workspacesChanged(let hostId, let remoteWorkspaces):
            try? topologyStore.replaceWorkspaces(forHost: hostId, with: remoteWorkspaces)
            workspaces = topologyStore.loadActiveWorkspaces()
        case .sessionSummaryChanged(let hostId, let session):
            mergeSessionSummary(session, forHost: hostId)
        case .sessionDeleted(let hostId, let sessionId):
            purgeLocalSession(ScopedSessionID(hostId: hostId, sessionId: sessionId))
        case .historyRefresh(let id, let error):
            historyErrors[id] = error
        case .history(let id, let page):
            // A new subscription may point at a rebuilt daemon cache with a lower sequence.
            if !page.delta, page.throughSeq < cachedSeq(for: id) {
                windows[id] = nil
                readingPositions[id] = nil
            }
            install(page, for: id)
        case .historyChanged(let id):
            if id == activeSessionId { synchronize(id) }
        case .sessionUpdate(let hostId, let envelope):
            applySessionUpdate(hostId: hostId, envelope: envelope)
        case .permissionRequested(let approval):
            upsertApproval(approval)
        case .permissionResolved(let hostId, let approvalId, _, _):
            let scoped = ScopedApprovalID(hostId: hostId, approvalId: approvalId)
            pendingApprovals.removeAll(where: { $0.id == scoped })
        }
    }

    private func mergeSessionSummary(_ session: SessionSummary, forHost hostId: String) {
        var list = sessionsByHost[hostId] ?? []
        if session.closed {
            list.removeAll(where: { $0.sessionId == session.sessionId })
        } else if let idx = list.firstIndex(where: { $0.sessionId == session.sessionId }) {
            list[idx] = session
        } else {
            list.insert(session, at: 0)
        }
        sessionsByHost[hostId] = list
        cacheStore.saveSessions(list, forHost: hostId)
    }

    private func install(_ page: HistoryPage, for id: ScopedSessionID) {
        var window = windows[id] ?? HistoryWindow()
        guard page.throughSeq >= window.through, sessionSummary(for: id) != nil || activeSessionId == id else { return }
        if !page.delta {
            if window.generation != page.generation { readingPositions[id] = nil }
            contextUsage[id] = nil
            availableCommands[id] = nil
        }
        window.readingPosition = readingPositions[id] == nil ? nil : window.items.first?.position
        if page.delta {
            window.merge(page.messages, through: page.throughSeq)
        } else {
            window.replace(page.messages, older: page.olderCursor, through: page.throughSeq)
        }
        window.generation = page.generation
        windows[id] = window
        timelines[id] = window.items
        lastSeqBySession[id] = window.through
        if !page.delta || page.messages.contains(where: \.affectsQuestions) {
            updateQuestions(in: window.tail, for: id)
        }
        for update in [page.commands, page.usage].compactMap({ $0 }) {
            if let envelope = SessionUpdateEnvelope.parse(from: .object([
                "sessionId": .string(id.sessionId), "update": update
            ])) { applySessionUpdate(hostId: id.hostId, envelope: envelope) }
        }
        scheduleCache(id)
    }

    private func updateQuestions(in items: [TimelineItem], for id: ScopedSessionID) {
        let previous = questionDrafts[id] ?? []
        let pending = QuestionDraft.pending(in: items, retaining: previous)
        if !pending.elementsEqual(previous, by: { $0 === $1 }) {
            questionDrafts[id] = pending.isEmpty ? nil : pending
        }
    }

    private func scheduleCache(_ id: ScopedSessionID) {
        guard cacheTasks[id] == nil else { return }
        cacheTasks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self else { return }
            self.cacheTasks[id] = nil
            guard let items = self.timelines[id] else { return }
            let seq = self.cachedSeq(for: id)
            let window = self.windows[id]
            let tail = window?.through == seq ? window?.tail : nil
            self.cacheStore.enqueueTimeline(tail ?? items, lastAppliedSeq: seq, for: id)
        }
    }

    // Never await an RPC on the socket's notification reader.
    private func synchronize(_ id: ScopedSessionID) {
        guard let connection = connections[id.hostId] else { return }
        dirty.insert(id)
        guard syncing.insert(id).inserted else { return }
        Task {
            defer { syncing.remove(id) }
            while dirty.remove(id) != nil {
                do {
                    try await Task.sleep(for: .milliseconds(32))
                    let cursor = Int(windows[id]?.through ?? 0)
                    let page = try await connection.history(id.sessionId, cursor: "afterSeq", value: cursor)
                    install(page, for: id)
                } catch {
                    lastErrorMessage = error.localizedDescription
                    await connection.reconnectNow()
                    return
                }
            }
        }
    }

    public func hasOlder(_ id: ScopedSessionID) -> Bool { windows[id]?.older != nil }
    public func hasNewer(_ id: ScopedSessionID) -> Bool { windows[id]?.newer != nil }

    public func loadOlder(_ id: ScopedSessionID) async throws {
        guard let before = windows[id]?.older else { return }
        try await loadPage(id, cursor: "before", value: before)
    }

    public func loadNewer(_ id: ScopedSessionID) async throws {
        guard let after = windows[id]?.newer else { return }
        try await loadPage(id, cursor: "after", value: after)
    }

    private func loadPage(_ id: ScopedSessionID, cursor: String, value: Int) async throws {
        guard let connection = connections[id.hostId], paging.insert(id).inserted else { return }
        defer { paging.remove(id) }
        let generation = windows[id]?.generation
        let page = try await connection.history(id.sessionId, cursor: cursor, value: value)
        guard var window = windows[id], generation == window.generation else { return }
        guard window.generation == page.generation else {
            // A refresh replaced the snapshot while the page was in flight.
            synchronize(id)
            return
        }
        if cursor == "before" {
            guard window.older == value else { return }
            window.prepend(page.messages, older: page.olderCursor)
        } else {
            guard window.newer == value else { return }
            window.append(page.messages, newer: page.newerCursor)
        }
        windows[id] = window
        timelines[id] = window.items
        scheduleCache(id)
    }

    public func showLatest(_ id: ScopedSessionID) {
        guard var window = windows[id], window.newer != nil else { return }
        window.latest()
        windows[id] = window
        timelines[id] = window.items
    }

    public func expandMessage(_ message: String, in id: ScopedSessionID) async throws {
        guard let connection = connections[id.hostId], let generation = windows[id]?.generation else { return }
        let item = try await connection.message(id.sessionId, id: message)
        guard windows[id]?.generation == generation else { return }
        windows[id]?.expand(item)
        timelines[id] = windows[id]?.items
    }

    private func applySessionUpdate(hostId: String, envelope: SessionUpdateEnvelope) {
        let scopedId = ScopedSessionID(hostId: hostId, sessionId: envelope.sessionId)
        var items = timelines[scopedId] ?? []
        let prevSeq = lastSeqBySession[scopedId] ?? 0
        let newSeq = TimelineReducer.apply(envelope, to: &items, lastAppliedSeq: prevSeq)
        timelines[scopedId] = items
        if newSeq > prevSeq {
            lastSeqBySession[scopedId] = newSeq
            scheduleCache(scopedId)
        } else if case .historyReplace = envelope.update {
            scheduleCache(scopedId)
        }

        switch envelope.update {
        case .toolCall, .toolCallUpdate, .historyReplace, .userMessageChunk:
            if windows[scopedId] == nil { updateQuestions(in: items, for: scopedId) }
        case .sessionInfoUpdate:
            // Titles come from authoritative session summaries so user renames are never overwritten on replay.
            break
        case .availableCommandsUpdate(let cmds):
            availableCommands[scopedId] = cmds
        case .usageUpdate(let used, let size):
            contextUsage[scopedId] = ContextUsage(used: used, size: size)
        default:
            break
        }
    }

    private func upsertApproval(_ approval: ScopedApproval) {
        if let idx = pendingApprovals.firstIndex(where: { $0.id == approval.id }) {
            pendingApprovals[idx] = approval
        } else {
            pendingApprovals.append(approval)
        }
    }
}

#if DEBUG
extension MultiHostManager {
    /// Isolated fixtures for SwiftUI previews. No credentials or live transport.
    public static func preview() -> MultiHostManager {
        let manager = MultiHostManager(
            keychainStore: HostKeychainStore(backend: InMemorySecretBackend()),
            topologyStore: WorkspaceTopologyStore(backend: InMemoryKVBackend()),
            cacheStore: LocalCacheStore(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("RelativityPreview"))
        )
        manager.hosts = ["Mac Studio", "Build host"].enumerated().map { index, name in
            HostProfile(
                id: "preview-\(index)", displayName: name, endpointURL: "wss://preview.invalid",
                accentColor: index == 0 ? .blue : .purple, isEnabled: false)
        }
        let harnesses = [
            HarnessSpec(id: "codex", name: "Codex", command: "codex"),
            HarnessSpec(id: "agy", name: "Agy", command: "agy"),
            HarnessSpec(id: "claude", name: "Claude Code", command: "claude"),
        ]
        for host in manager.hosts {
            manager.hostInfos[host.id] = HostInfo(
                hostId: host.id, hostName: host.displayName, daemonVersion: "preview", os: "preview",
                arch: "arm64", connectedClients: 0, harnesses: harnesses, workspaceRoots: [], scratchDir: "/tmp")
        }
        manager.hostStates = ["preview-0": .connected, "preview-1": .disconnected]
        let workspace = WorkspaceRecord(
            id: "preview-dragonfly", hostId: "preview-0", displayName: "DragonFlyBSD",
            directories: [WorkspaceDirectory(path: "/src/DragonFlyBSD"), WorkspaceDirectory(path: "/src/DeltaPorts")]
        )
        do {
            try manager.upsertWorkspace(workspace)
        } catch {
            preconditionFailure("Invalid preview workspace: \(error)")
        }
        manager.pendingApprovals = [
            ScopedApproval(
                hostId: "preview-0", approvalId: "review", sessionId: "sample-3", toolName: "Shell",
                toolCall: .object(["title": .string("git log -5 -- sys/vm/vm_fault.c")]),
                options: [
                    PermissionOption(optionId: "allow", name: "Allow once", kind: "allow_once"),
                    PermissionOption(optionId: "deny", name: "Deny", kind: "reject_once"),
                ], createdAt: "2026-12-18T00:00:00Z")
        ]
        let titles = ["VM fault review", "Tool activity", "Streaming", "Approval", "Failure", "Large diff"]
        for index in 0..<200 {
            let host = index < 100 && index != 1 ? "preview-0" : "preview-1"
            let session = SessionSummary(
                sessionId: "sample-\(index)",
                harnessId: (6..<26).contains(index) ? "codex" : harnesses[index % harnesses.count].id,
                sessionKind: index >= 26 ? .chat : .workspace,
                workspaceId: index < 6 && index != 1 ? workspace.id : nil,
                projectId: (6..<26).contains(index) ? "preview-\(index / 10)" : nil,
                projectName: (6..<26).contains(index) ? "Project \(index / 10)" : nil,
                executionMode: .local,
                cwd: index < 6 ? "/src/DragonFlyBSD" : "/src/Project-\(index / 10)",
                additionalDirectories: [], sourceRepoPath: nil, worktreeBranch: "main", worktreeBaseRef: nil,
                title: index < titles.count ? titles[index] : "工作区 \(index) · A very long conversation title",
                configOptions: index == 0 ? [
                    ConfigOption(id: "model", name: "Model", currentValue: "codex",
                                 options: [.init(value: "codex", name: "GPT-5.4")]),
                    ConfigOption(id: "thought", name: "Reasoning", currentValue: "high",
                                 options: [.init(value: "high", name: "High")]),
                    ConfigOption(id: "mode", name: "Mode", currentValue: "standard",
                                 options: [.init(value: "standard", name: "Default")])
                ] : nil, modes: nil,
                runState: index == 3 ? .waitingApproval : index == 2 ? .running : index == 4 ? .crashed : .idle,
                latestSeq: 0, closed: false, pendingApprovalCount: index == 3 ? 1 : 0,
                createdAt: "2026-12-18T00:00:00Z",
                updatedAt: index < 6
                    ? "2026-12-18T00:00:0\(6 - index)Z" : "2026-12-18T00:00:00Z"
            )
            manager.sessionsByHost[host, default: []].append(session)
            let id = ScopedSessionID(hostId: host, sessionId: session.sessionId)
            switch index {
            case 1:
                manager.timelines[id] = (0..<100).map { step in
                    TimelineItem(id: "step-\(step)", role: .tool, text: "Read vm_fault.c",
                                 toolCall: TimelineToolCall(toolCallId: String(step), name: "read",
                                     title: "Read vm_fault.c", status: step == 99 ? "failed" : "completed"))
                }
            case 2:
                manager.timelines[id] = [TimelineItem(role: .assistant, text: "正在分析调用路径…")]
            case 4:
                manager.timelines[id] = [TimelineItem(role: .system, text: "Process exited unexpectedly")]
            case 5:
                manager.timelines[id] = [TimelineItem(role: .assistant,
                    text: "```diff\n" + String(repeating: "-old\n+new\n", count: 300) + "```")]
            default:
                manager.timelines[id] = [
                    TimelineItem(role: .user, text: "检查 vm_fault 的 PIP 生命周期，先别改代码。"),
                    TimelineItem(role: .assistant, text: """
                    我沿着 `vm_fault()` 检查了对象切换路径。

                    ### 需要确认的路径
                    命中下层对象时，先核对 PIP 的获取和释放顺序。

                    ```c
                    if (object != first_object) {
                        vm_object_pip_wakeup(object);
                    }
                    ```

                    | Path | 检查项 |
                    | --- | --- |
                    | lower | PIP |
                    """)
                ]
            }
        }
        manager.activeSessionId = ScopedSessionID(hostId: "preview-0", sessionId: "sample-0")
        return manager
    }
}
#endif
