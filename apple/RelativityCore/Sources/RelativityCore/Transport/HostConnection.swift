import Foundation
import Network

public enum HostEvent: Sendable {
    case stateChanged(hostId: String, state: HostConnectionState)
    case hostInfoLoaded(hostId: String, info: HostInfo)
    case sessionsLoaded(hostId: String, sessions: [SessionSummary], pendingApprovals: [ScopedApproval])
    case workspacesLoaded(hostId: String, workspaces: [WorkspaceRecord])
    case workspacesChanged(hostId: String, workspaces: [WorkspaceRecord])
    case sessionSummaryChanged(hostId: String, session: SessionSummary)
    case sessionDeleted(hostId: String, sessionId: String)
    case history(ScopedSessionID, HistoryPage)
    case historyRefresh(ScopedSessionID, error: String?)
    case historyChanged(ScopedSessionID)
    case sessionUpdate(hostId: String, envelope: SessionUpdateEnvelope)
    case permissionRequested(approval: ScopedApproval)
    case permissionResolved(hostId: String, approvalId: String, sessionId: String, optionId: String?)
}

public struct SubscribeResult: Codable, Sendable, Equatable {
    let history: HistoryPage?
    let canRefresh: Bool?
    public let subscribed: Bool
    public let sessionId: String
    public let resyncRequired: Bool
    public let latestSeq: UInt64
    public let pendingApprovals: [ApprovalRecordPayload]
}

public struct CreateSessionResult: Sendable, Equatable {
    public let sessionId: String
    public let summary: SessionSummary?
    public let configOptions: [ConfigOption]?
    public let modes: SessionModesState?
}

public struct PermissionRespondResult: Codable, Sendable, Equatable {
    public let applied: Bool
    public let approvalId: String?
    public let optionId: String?
    public let resolvedBy: String?
    public let reason: String?
}

public enum HostConnectionError: Error, LocalizedError, Sendable {
    case notConnected
    case invalidEndpoint
    case rpc(RpcError)
    case timeout
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Host is not connected"
        case .invalidEndpoint:
            return "Invalid WebSocket endpoint URL"
        case .rpc(let err):
            return err.message
        case .timeout:
            return "RPC request timed out"
        case .cancelled:
            return "Request cancelled"
        }
    }
}

/// Manages a single peer `relativityd` WebSocket connection with automatic reconnect,
/// heartbeat pings, path monitoring, and concurrent JSON-RPC request matching.
public actor HostConnection {
    public nonisolated let hostId: String

    private var profile: HostProfile
    private var token: String
    private let onEvent: @Sendable (HostEvent) async -> Void

    private var isStopped = true
    private var nextRequestId: Int64 = 1
    private var reconnectAttempt = 0
    private var currentTask: URLSessionWebSocketTask?
    private var currentSession: URLSession?
    private var loopTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkStatus: NWPath.Status?
    private let monitorQueue: DispatchQueue
    private var pendingRequests: [Int64: CheckedContinuation<JSONValue, Error>] = [:]
    private var refreshing = Set<String>()
    private var activeSubscribedSessionId: String?
    private var activeAfterSeqProvider: (@Sendable (String) async -> UInt64)?

    public init(
        profile: HostProfile,
        token: String,
        onEvent: @escaping @Sendable (HostEvent) async -> Void
    ) {
        self.hostId = profile.id
        self.profile = profile
        self.token = token
        self.onEvent = onEvent
        self.monitorQueue = DispatchQueue(label: "dev.relativity.netmon.\(profile.id)")
    }

    public func setAfterSeqProvider(_ provider: @escaping @Sendable (String) async -> UInt64) {
        self.activeAfterSeqProvider = provider
    }

    public func updateCredentials(profile: HostProfile, token: String) {
        let endpointChanged = self.profile.endpointURL != profile.endpointURL || self.token != token
        self.profile = profile
        self.token = token
        if endpointChanged && !isStopped {
            reconnectNow()
        }
    }

    public func setActiveSubscription(sessionId: String?) {
        self.activeSubscribedSessionId = sessionId
    }

    public func start() {
        guard isStopped else { return }
        isStopped = false
        startPathMonitor()
        startLoop()
    }

    public func stop() {
        isStopped = true
        heartbeatTask?.cancel()
        heartbeatTask = nil
        loopTask?.cancel()
        loopTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        cancelActiveSocket()
        failAllPending(with: HostConnectionError.cancelled)
    }

    public func reconnectNow() {
        guard !isStopped else { return }
        reconnectAttempt = 0
        cancelActiveSocket()
    }

    // MARK: - Typed RPC APIs

    public func fetchHostInfo() async throws -> HostInfo {
        let val = try await call(method: "x-relativity/host.info", params: .object([:]))
        return try ACPCodec.decodeValue(HostInfo.self, from: val)
    }

    public func listSessions(includeClosed: Bool = false) async throws -> (
        sessions: [SessionSummary],
        pendingApprovals: [ScopedApproval]
    ) {
        let val = try await call(
            method: "x-relativity/sessions.list",
            params: .object(["includeClosed": .bool(includeClosed)])
        )
        let sessionsVal = val["sessions"] ?? .array([])
        let approvalsVal = val["pendingApprovals"] ?? .array([])
        let sessions = try ACPCodec.decodeValue([SessionSummary].self, from: sessionsVal)
        let records = try ACPCodec.decodeValue([ApprovalRecordPayload].self, from: approvalsVal)
        let scoped = records.map { ScopedApproval(hostId: hostId, from: $0) }
        return (sessions, scoped)
    }

    public func browseDirectory(path: String? = nil) async throws -> BrowseDirectoryResponse {
        var obj: [String: JSONValue] = [:]
        if let path { obj["path"] = .string(path) }
        let val = try await call(method: "x-relativity/workspaces.browse", params: .object(obj))
        return try ACPCodec.decodeValue(BrowseDirectoryResponse.self, from: val)
    }

    public func subscribeSession(sessionId: String, afterSeq: UInt64 = 0) async throws -> SubscribeResult {
        activeSubscribedSessionId = sessionId
        let val = try await call(
            method: "x-relativity/session.subscribe",
            params: .object([
                "sessionId": .string(sessionId),
                "paged": .bool(true),
                "cacheFirst": .bool(true),
                "afterSeq": .number(Double(afterSeq))
            ])
        )
        let subscription = try ACPCodec.decodeValue(SubscribeResult.self, from: val)
        let id = ScopedSessionID(hostId: hostId, sessionId: sessionId)
        // An empty daemon cache is not an authoritative empty conversation.
        let awaitingSnapshot =
            subscription.canRefresh == true
            && subscription.history?.throughSeq == 0 && subscription.history?.messages.isEmpty == true
        if let history = subscription.history, !awaitingSnapshot {
            await onEvent(.history(id, history))
        }
        if subscription.canRefresh == true, refreshing.insert(sessionId).inserted {
            defer { refreshing.remove(sessionId) }
            do {
                let result = try await call(
                    method: "x-relativity/session.refresh",
                    params: .object(["sessionId": .string(sessionId)]),
                    timeoutSeconds: 120
                )
                guard case .object(let response) = result, response["refreshed"] == .bool(true) else {
                    throw CocoaError(.coderReadCorrupt)
                }
                if awaitingSnapshot {
                    let snapshot = try await history(sessionId, cursor: "afterSeq", value: 0)
                    await onEvent(.history(id, snapshot))
                }
                await onEvent(.historyRefresh(id, error: nil))
            } catch {
                await onEvent(.historyRefresh(id, error: error.localizedDescription))
            }
        }
        return subscription
    }

    func history(_ sessionId: String, cursor: String, value: Int) async throws -> HistoryPage {
        let reply = try await call(method: "x-relativity/session.history", params: .object([
            "sessionId": .string(sessionId), cursor: .number(Double(value))
        ]))
        return try ACPCodec.decodeValue(HistoryPage.self, from: reply)
    }

    func message(_ sessionId: String, id: String) async throws -> TimelineItem {
        let reply = try await call(method: "x-relativity/session.message", params: .object([
            "sessionId": .string(sessionId), "id": .string(id)
        ]))
        return try ACPCodec.decodeValue(TimelineItem.self, from: reply)
    }

    public func unsubscribeSession(sessionId: String) async throws {
        if activeSubscribedSessionId == sessionId {
            activeSubscribedSessionId = nil
        }
        _ = try await call(
            method: "x-relativity/session.unsubscribe",
            params: .object(["sessionId": .string(sessionId)])
        )
    }

    public func createChatSession(harnessId: String = "agy") async throws -> CreateSessionResult {
        try await createSessionRaw(params: .object([
            "mcpServers": .array([]),
            "_meta": .object([
                "harnessId": .string(harnessId),
                "sessionKind": .string("chat")
            ])
        ]))
    }

    public func createLocalWorkspaceSession(
        workspaceId: String,
        cwd: String,
        additionalDirectories: [String],
        harnessId: String = "agy"
    ) async throws -> CreateSessionResult {
        var obj: [String: JSONValue] = [
            "cwd": .string(cwd),
            "mcpServers": .array([]),
            "_meta": .object([
                "harnessId": .string(harnessId),
                "sessionKind": .string("workspace"),
                "workspaceId": .string(workspaceId),
                "executionMode": .string("local")
            ])
        ]
        if !additionalDirectories.isEmpty {
            obj["additionalDirectories"] = .array(additionalDirectories.map { .string($0) })
        }
        return try await createSessionRaw(params: .object(obj))
    }

    public func createWorktreeSession(
        workspaceId: String,
        sourceRepoPath: String,
        baseRef: String? = nil,
        harnessId: String = "agy"
    ) async throws -> CreateSessionResult {
        var meta: [String: JSONValue] = [
            "harnessId": .string(harnessId),
            "sessionKind": .string("workspace"),
            "workspaceId": .string(workspaceId),
            "executionMode": .string("worktree"),
            "sourceRepoPath": .string(sourceRepoPath)
        ]
        if let baseRef, !baseRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            meta["baseRef"] = .string(baseRef)
        }
        return try await createSessionRaw(params: .object([
            "mcpServers": .array([]),
            "_meta": .object(meta)
        ]))
    }

    private func createSessionRaw(params: JSONValue) async throws -> CreateSessionResult {
        let val = try await call(method: "session/new", params: params, timeoutSeconds: 60)
        guard let sessionId = val["sessionId"]?.stringValue else {
            throw ACPCodecError.invalidResponseShape("session/new missing sessionId")
        }
        let summary = val["sessionSummary"].flatMap { try? ACPCodec.decodeValue(SessionSummary.self, from: $0) }
        let configOptions = val["configOptions"].flatMap { try? ACPCodec.decodeValue([ConfigOption].self, from: $0) }
        let modes = val["modes"].flatMap { try? ACPCodec.decodeValue(SessionModesState.self, from: $0) }
        return CreateSessionResult(
            sessionId: sessionId,
            summary: summary,
            configOptions: configOptions,
            modes: modes
        )
    }

    public func sendPrompt(
        sessionId: String,
        text: String,
        attachments: [PromptAttachment] = [],
        harnessId: String? = nil
    ) async throws -> JSONValue {
        let promptBlocks = Self.promptBlocks(text: text, attachments: attachments, harnessId: harnessId)
        return try await call(
            method: "session/prompt",
            params: .object([
                "sessionId": .string(sessionId),
                "prompt": .array(promptBlocks)
            ]),
            timeoutSeconds: 600
        )
    }

    static func promptBlocks(text: String, attachments: [PromptAttachment], harnessId: String? = nil) -> [JSONValue] {
        var promptBlocks: [JSONValue] = []
        if !text.isEmpty {
            promptBlocks.append(.object(["type": .string("text"), "text": .string(text)]))
        }
        for attachment in attachments {
            if attachment.isImage {
                promptBlocks.append(.object([
                    "type": .string("image"),
                    "data": .string(attachment.data.base64EncodedString()),
                    "mimeType": .string(attachment.mimeType)
                ]))
            } else if harnessId != "codex", harnessId != "claude", attachment.data.count <= 256 * 1024,
                      let utf8Text = String(data: attachment.data, encoding: .utf8) {
                promptBlocks.append(.object([
                    "type": .string("text"),
                    "text": .string("--- File: \(attachment.filename) ---\n\(utf8Text)")
                ]))
            } else {
                promptBlocks.append(.object([
                    "type": .string("resource"),
                    "resource": .object([
                        "uri": .string("file:///\(attachment.filename)"),
                        "mimeType": .string(attachment.mimeType),
                        "blob": .string(attachment.data.base64EncodedString())
                    ])
                ]))
            }
        }

        return promptBlocks
    }

    public func cancelSession(sessionId: String) async throws {
        _ = try await call(
            method: "session/cancel",
            params: .object(["sessionId": .string(sessionId)])
        )
    }

    public func closeSession(sessionId: String) async throws {
        _ = try await call(
            method: "session/close",
            params: .object(["sessionId": .string(sessionId)])
        )
    }

    public func renameSession(sessionId: String, title: String) async throws -> SessionSummary {
        let res = try await call(
            method: "x-relativity/session.rename",
            params: .object([
                "sessionId": .string(sessionId),
                "title": .string(title)
            ])
        )
        guard let sessionVal = res["session"] else {
            throw HostConnectionError.rpc(RpcError(code: -32603, message: "missing session in rename response"))
        }
        return try ACPCodec.decodeValue(SessionSummary.self, from: sessionVal)
    }

    public func deleteSession(sessionId: String) async throws {
        _ = try await call(
            method: "x-relativity/session.delete",
            params: .object(["sessionId": .string(sessionId)])
        )
    }

    public func listWorkspaces() async throws -> [WorkspaceRecord] {
        let res = try await call(method: "x-relativity/workspaces.list", params: .object([:]))
        guard let listVal = res["workspaces"] else { return [] }
        return try Self.decodeWorkspaceValue([WorkspaceRecord].self, from: listVal)
    }

    @discardableResult
    public func upsertWorkspace(_ workspace: WorkspaceRecord) async throws -> WorkspaceRecord {
        let encoded = try Self.encodeWorkspaceValue(workspace)
        let res = try await call(
            method: "x-relativity/workspaces.upsert",
            params: .object(["workspace": encoded])
        )
        guard let wsVal = res["workspace"] else {
            throw HostConnectionError.rpc(RpcError(code: -32603, message: "missing workspace in upsert response"))
        }
        return try Self.decodeWorkspaceValue(WorkspaceRecord.self, from: wsVal)
    }

    public func deleteWorkspace(id: String) async throws {
        _ = try await call(
            method: "x-relativity/workspaces.delete",
            params: .object(["workspaceId": .string(id)])
        )
    }

    public func loadSession(sessionId: String, cwd: String) async throws -> JSONValue {
        try await call(
            method: "session/load",
            params: .object([
                "sessionId": .string(sessionId),
                "cwd": .string(cwd),
                "mcpServers": .array([])
            ]),
            timeoutSeconds: 60
        )
    }

    public func resumeSession(sessionId: String, cwd: String) async throws -> JSONValue {
        try await call(
            method: "session/resume",
            params: .object([
                "sessionId": .string(sessionId),
                "cwd": .string(cwd),
                "mcpServers": .array([])
            ])
        )
    }

    public func setMode(sessionId: String, modeId: String) async throws {
        _ = try await call(
            method: "session/set_mode",
            params: .object([
                "sessionId": .string(sessionId),
                "modeId": .string(modeId)
            ])
        )
    }

    public func setConfigOption(sessionId: String, configId: String, value: String) async throws -> [ConfigOption] {
        let res = try await call(
            method: "session/set_config_option",
            params: .object([
                "sessionId": .string(sessionId),
                "configId": .string(configId),
                "value": .string(value)
            ])
        )
        if let opts = res["configOptions"] {
            return try ACPCodec.decodeValue([ConfigOption].self, from: opts)
        }
        return []
    }

    public func respondPermission(
        approvalId: String,
        sessionId: String,
        optionId: String,
        resolvedBy: String,
        answers: [String: JSONValue] = [:]
    ) async throws -> PermissionRespondResult {
        let val = try await call(
            method: "x-relativity/permission.respond",
            params: .object([
                "approvalId": .string(approvalId),
                "sessionId": .string(sessionId),
                "optionId": .string(optionId),
                "resolvedBy": .string(resolvedBy),
                "answers": .object(answers),
            ])
        )
        return try ACPCodec.decodeValue(PermissionRespondResult.self, from: val)
    }

    public func fetchGitDiff(cwd: String) async throws -> GitDiffResponse {
        let val = try await call(
            method: "x-relativity/workspace.gitDiff",
            params: .object(["cwd": .string(cwd)])
        )
        return try ACPCodec.decodeValue(GitDiffResponse.self, from: val)
    }

    public func readFile(
        cwd: String,
        path: String,
        startLine: Int? = nil,
        endLine: Int? = nil
    ) async throws -> ReadFileResponse {
        var obj: [String: JSONValue] = [
            "cwd": .string(cwd),
            "path": .string(path)
        ]
        if let startLine { obj["startLine"] = .number(Double(startLine)) }
        if let endLine { obj["endLine"] = .number(Double(endLine)) }
        let val = try await call(method: "x-relativity/workspace.readFile", params: .object(obj))
        return try ACPCodec.decodeValue(ReadFileResponse.self, from: val)
    }

    public func listWorktrees(workspaceId: String? = nil, sourceRepoPath: String? = nil) async throws -> [WorktreeInfo] {
        var obj: [String: JSONValue] = [:]
        if let workspaceId { obj["workspaceId"] = .string(workspaceId) }
        if let sourceRepoPath { obj["sourceRepoPath"] = .string(sourceRepoPath) }
        let val = try await call(method: "x-relativity/worktree.list", params: .object(obj))
        return try ACPCodec.decodeValue([WorktreeInfo].self, from: val["worktrees"] ?? .array([]))
    }

    public func cleanupWorktree(sessionId: String, deleteBranch: Bool = true, force: Bool = false) async throws {
        _ = try await call(
            method: "x-relativity/worktree.cleanup",
            params: .object([
                "sessionId": .string(sessionId),
                "deleteBranch": .bool(deleteBranch),
                "force": .bool(force)
            ])
        )
    }

    public func fetchAdminInventory() async throws -> AdminInventory {
        let val = try await call(method: "x-relativity/admin.inventory", params: .object([:]))
        return try ACPCodec.decodeValue(AdminInventory.self, from: val)
    }

    public func toggleAdminItem(kind: String, name: String, enabled: Bool) async throws -> ToggleResult {
        let val = try await call(
            method: "x-relativity/admin.toggle",
            params: .object([
                "kind": .string(kind),
                "name": .string(name),
                "enabled": .bool(enabled)
            ])
        )
        return try ACPCodec.decodeValue(ToggleResult.self, from: val)
    }

    // MARK: - Core JSON-RPC Transport

    public func call(
        method: String,
        params: JSONValue,
        timeoutSeconds: TimeInterval = 20
    ) async throws -> JSONValue {
        guard let wsTask = currentTask else {
            throw HostConnectionError.notConnected
        }

        let reqId = nextRequestId
        nextRequestId += 1
        let request = JsonRpcRequest(id: .int(reqId), method: method, params: params)
        let text = try ACPCodec.encodeRequest(request)

        return try await withCheckedThrowingContinuation { continuation in
            pendingRequests[reqId] = continuation

            Task { [weak self] in
                do {
                    try await wsTask.send(.string(text))
                } catch {
                    await self?.failPendingRequest(id: reqId, error: error)
                    return
                }
                if timeoutSeconds > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    await self?.failPendingRequest(id: reqId, error: HostConnectionError.timeout)
                }
            }
        }
    }

    private func failPendingRequest(id: Int64, error: Error) {
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func failAllPending(with error: Error) {
        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Connection Loop & Path Monitor

    private func startPathMonitor() {
        pathMonitor?.cancel()
        lastNetworkStatus = nil
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            Task { await self?.handleNetworkPathUpdate(status) }
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
    }

    private func handleNetworkPathUpdate(_ status: NWPath.Status) {
        let changed = lastNetworkStatus != nil && lastNetworkStatus != status
        lastNetworkStatus = status
        if changed && status == .satisfied {
            reconnectNow()
        }
    }

    private func cancelActiveSocket() {
        let task = currentTask
        currentTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        currentSession?.invalidateAndCancel()
        currentSession = nil
    }

    private func startLoop() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            guard let self else { return }
            await self.runConnectionLoop()
        }
    }

    private func runConnectionLoop() async {
        while !Task.isCancelled && !isStopped {
            if reconnectAttempt == 0 {
                await onEvent(.stateChanged(hostId: hostId, state: .connecting))
            } else {
                await onEvent(.stateChanged(hostId: hostId, state: .reconnecting(attempt: reconnectAttempt)))
            }

            let unauthorized = await runSingleWebSocketSession()
            if isStopped || Task.isCancelled { break }
            if unauthorized {
                await onEvent(.stateChanged(hostId: hostId, state: .unauthorized))
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                continue
            }

            reconnectAttempt += 1
            let backoffSeconds = min(15.0, pow(2.0, Double(min(reconnectAttempt - 1, 4))))
            try? await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
        }
        await onEvent(.stateChanged(hostId: hostId, state: .disconnected))
    }

    private func runSingleWebSocketSession() async -> Bool {
        guard let wsURL = profile.webSocketURL else {
            await onEvent(.stateChanged(hostId: hostId, state: .error("Invalid WebSocket URL")))
            return false
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: wsURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let wsTask = session.webSocketTask(with: req)
        wsTask.maximumMessageSize = 64 * 1024 * 1024
        currentSession = session
        currentTask = wsTask
        wsTask.resume()

        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak wsTask] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let wsTask else { break }
                wsTask.sendPing { error in
                    if error != nil {
                        wsTask.cancel(with: .abnormalClosure, reason: nil)
                    }
                }
            }
        }

        let bootstrapTask = Task { [weak self] in
            await self?.bootstrapAfterConnect()
        }

        defer {
            bootstrapTask.cancel()
            heartbeatTask?.cancel()
            heartbeatTask = nil
            wsTask.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            if currentTask === wsTask {
                currentTask = nil
                currentSession = nil
            }
            failAllPending(with: HostConnectionError.notConnected)
        }

        var didMarkConnected = false
        var wasUnauthorized = false

        while !Task.isCancelled && !isStopped {
            do {
                let message = try await wsTask.receive()
                if !didMarkConnected {
                    didMarkConnected = true
                    reconnectAttempt = 0
                    await onEvent(.stateChanged(hostId: hostId, state: .connected))
                }
                switch message {
                case .string(let text):
                    if let incoming = try? ACPCodec.decodeIncoming(text) {
                        await handleIncoming(incoming)
                    }
                case .data(let data):
                    if let incoming = try? ACPCodec.decodeIncoming(data) {
                        await handleIncoming(incoming)
                    }
                @unknown default:
                    break
                }
            } catch {
                if let http = wsTask.response as? HTTPURLResponse, http.statusCode == 401 {
                    wasUnauthorized = true
                }
                break
            }
        }
        return wasUnauthorized
    }

    private func bootstrapAfterConnect() async {
        do {
            let info = try await fetchHostInfo()
            await onEvent(.hostInfoLoaded(hostId: hostId, info: info))

            let (sessions, approvals) = try await listSessions(includeClosed: false)
            await onEvent(.sessionsLoaded(hostId: hostId, sessions: sessions, pendingApprovals: approvals))

            if let remoteWorkspaces = try? await listWorkspaces() {
                await onEvent(.workspacesLoaded(hostId: hostId, workspaces: remoteWorkspaces))
            }

            if let sid = activeSubscribedSessionId {
                let cursor = await activeAfterSeqProvider?(sid) ?? 0
                let sub = try await subscribeSession(sessionId: sid, afterSeq: cursor)
                if sub.resyncRequired, let cwd = sessions.first(where: { $0.sessionId == sid })?.cwd {
                    _ = try? await loadSession(sessionId: sid, cwd: cwd)
                }
            }
        } catch {
            // Failures during initial handshake will either retry via socket close or surface state
        }
    }

    private func handleIncoming(_ msg: JsonRpcIncomingMessage) async {
        switch msg {
        case .response(let resp):
            guard case .int(let idNum) = resp.id,
                  let cont = pendingRequests.removeValue(forKey: idNum) else {
                return
            }
            if let err = resp.error {
                cont.resume(throwing: HostConnectionError.rpc(err))
            } else {
                cont.resume(returning: resp.result ?? .null)
            }
        case .notification(let notif):
            await handleNotification(method: notif.method, params: notif.params ?? .null)
        case .request:
            break
        }
    }

    private func handleNotification(method: String, params: JSONValue) async {
        switch method {
        case "x-relativity/session.historyChanged":
            if let sid = params["sessionId"]?.stringValue {
                await onEvent(.historyChanged(ScopedSessionID(hostId: hostId, sessionId: sid)))
            }
        case "session/update":
            if let envelope = SessionUpdateEnvelope.parse(from: params) {
                await onEvent(.sessionUpdate(hostId: hostId, envelope: envelope))
            }
        case "x-relativity/session.summaryChanged":
            if let sessVal = params["session"],
               let summary = try? ACPCodec.decodeValue(SessionSummary.self, from: sessVal) {
                await onEvent(.sessionSummaryChanged(hostId: hostId, session: summary))
            }
        case "x-relativity/session.deleted":
            if let sessionId = params["sessionId"]?.stringValue {
                await onEvent(.sessionDeleted(hostId: hostId, sessionId: sessionId))
            }
        case "x-relativity/workspaces.changed":
            if let listVal = params["workspaces"],
               let list = try? Self.decodeWorkspaceValue([WorkspaceRecord].self, from: listVal) {
                await onEvent(.workspacesChanged(hostId: hostId, workspaces: list))
            }
        case "x-relativity/permission.requested":
            if let approvalId = params["approvalId"]?.stringValue,
               let sessionId = params["sessionId"]?.stringValue,
               let toolName = params["toolName"]?.stringValue {
                let toolCall = params["toolCall"] ?? .null
                let options = (params["options"]).flatMap { try? ACPCodec.decodeValue([PermissionOption].self, from: $0) } ?? []
                let createdAt = params["createdAt"]?.stringValue ?? ""
                let approval = ScopedApproval(
                    hostId: hostId,
                    approvalId: approvalId,
                    sessionId: sessionId,
                    toolName: toolName,
                    toolCall: toolCall,
                    options: options,
                    createdAt: createdAt
                )
                await onEvent(.permissionRequested(approval: approval))
            }
        case "x-relativity/permission.resolved":
            if let approvalId = params["approvalId"]?.stringValue,
               let sessionId = params["sessionId"]?.stringValue {
                let optionId = params["optionId"]?.stringValue
                await onEvent(.permissionResolved(
                    hostId: hostId,
                    approvalId: approvalId,
                    sessionId: sessionId,
                    optionId: optionId
                ))
            }
        default:
            break
        }
    }

    private static let workspaceEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let workspaceDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let str = try container.decode(String.self)
            let fracFormatter = ISO8601DateFormatter()
            fracFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fracFormatter.date(from: str) {
                return date
            }
            let stdFormatter = ISO8601DateFormatter()
            stdFormatter.formatOptions = [.withInternetDateTime]
            if let date = stdFormatter.date(from: str) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date string: \(str)"
            )
        }
        return decoder
    }()

    private static func encodeWorkspaceValue<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try workspaceEncoder.encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    private static func decodeWorkspaceValue<T: Decodable>(_ type: T.Type, from jsonValue: JSONValue) throws -> T {
        let data = try JSONEncoder().encode(jsonValue)
        return try workspaceDecoder.decode(type, from: data)
    }
}

extension HostConnection {
    public func codexAction(
        _ action: String, session: String, text: String = "", key: String? = nil,
        cursor: String? = nil, order: [String] = []
    ) async throws -> CodexActionPage {
        var params: [String: JSONValue] = ["sessionId": .string(session), "action": .string(action)]
        if !text.isEmpty { params["text"] = .string(text) }
        if let key { params["key"] = .string(key) }
        if !order.isEmpty { params["ids"] = .array(order.map(JSONValue.string)) }
        if let cursor { params["cursor"] = .string(cursor) }
        let response = try await call(
            method: "x-relativity/codex.action", params: .object(params), timeoutSeconds: 45
        )
        return try ACPCodec.decodeValue(CodexActionPage.self, from: response)
    }
}
