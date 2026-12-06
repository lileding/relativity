import Foundation
import Observation

@MainActor
@Observable
public final class RemoteAgyStore {
    public private(set) var connectionStatus: ConnectionStatus = .disconnected
    public private(set) var hostName: String = ""
    public private(set) var serverVersion: String = ""
    public private(set) var conversations: [ConversationSummary] = []
    public var selectedConversationId: String?
    public private(set) var stepsByConversation: [String: [TranscriptStep]] = [:]
    public private(set) var approvals: [ApprovalRequest] = []
    public private(set) var settings: RemoteApprovalSettings = RemoteApprovalSettings()
    public private(set) var lastError: String?
    public private(set) var isLoadingSteps: Bool = false

    private var apiClient: BridgeAPIClient?
    private var realtime: RealtimeConnection?
    private var currentConfig: BridgeConfiguration?
    private var latestSeq: UInt64 = 0

    public init() {}

    public var pendingApprovals: [ApprovalRequest] {
        approvals.filter { $0.status == .pending }
    }

    public var selectedConversation: ConversationSummary? {
        guard let id = selectedConversationId else { return nil }
        return conversations.first(where: { $0.id == id })
    }

    public func pendingApprovals(for conversationId: String) -> [ApprovalRequest] {
        pendingApprovals.filter { $0.conversationId == conversationId }
    }

    public func connect(baseURLString: String, token: String) async {
        disconnect()
        lastError = nil

        do {
            let config = try BridgeConfiguration(baseURLString: baseURLString, token: token)
            self.currentConfig = config
            let client = BridgeAPIClient(config: config)
            self.apiClient = client
            self.connectionStatus = .connecting

            try await syncFullSnapshot(using: client)

            let conn = RealtimeConnection(
                config: config,
                initialSeq: latestSeq,
                onEvent: { [weak self] ev in
                    await self?.handleSequencedEvent(ev)
                },
                onStatusChange: { [weak self] status in
                    await self?.handleStatusChange(status)
                }
            )
            self.realtime = conn
            conn.start()
        } catch {
            self.connectionStatus = .error(error.localizedDescription)
            self.lastError = error.localizedDescription
        }
    }

    public func disconnect() {
        realtime?.stop()
        realtime = nil
        apiClient = nil
        currentConfig = nil
        connectionStatus = .disconnected
    }

    public func reconnectIfNeeded() {
        realtime?.reconnectNow()
        Task { [weak self] in
            guard let self, let client = self.apiClient else { return }
            try? await self.syncFullSnapshot(using: client)
        }
    }

    public func refreshAll() async {
        guard let client = apiClient else { return }
        do {
            try await syncFullSnapshot(using: client)
            if let selectedId = selectedConversationId {
                await loadSteps(conversationId: selectedId, incremental: true)
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func loadSteps(conversationId: String, incremental: Bool = false) async {
        guard let client = apiClient else { return }
        isLoadingSteps = true
        defer { isLoadingSteps = false }

        let existing = stepsByConversation[conversationId] ?? []
        let afterStep: Int64? = incremental ? existing.last.map { Int64($0.stepIndex) } : nil

        do {
            let resp = try await client.fetchSteps(conversationId: conversationId, afterStep: afterStep)
            if incremental && !existing.isEmpty {
                mergeSteps(conversationId: conversationId, incoming: resp.steps)
            } else {
                stepsByConversation[conversationId] = resp.steps.sorted(by: { $0.stepIndex < $1.stepIndex })
            }
            if resp.latestSeq > latestSeq {
                latestSeq = resp.latestSeq
                realtime?.updateCursor(latestSeq)
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func decideApproval(id: String, decision: ApprovalDecisionKind, reason: String? = nil) async {
        guard let client = apiClient else { return }
        do {
            let updated = try await client.submitApprovalDecision(id: id, decision: decision, reason: reason)
            upsertApproval(updated)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func setRemoteApprovalEnabled(_ enabled: Bool) async {
        guard let client = apiClient else { return }
        do {
            settings = try await client.updateRemoteApprovalSettings(enabled: enabled)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func queueFollowUp(conversationId: String, message: String) async -> Bool {
        guard let client = apiClient else { return false }
        do {
            let updated = try await client.queueFollowUp(conversationId: conversationId, message: message)
            upsertConversation(updated)
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    public func cancelFollowUp(conversationId: String) async {
        guard let client = apiClient else { return }
        do {
            let updated = try await client.cancelFollowUp(conversationId: conversationId)
            upsertConversation(updated)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public static func testConnection(baseURLString: String, token: String) async throws -> ServerInfoResponse {
        let config = try BridgeConfiguration(baseURLString: baseURLString, token: token)
        let client = BridgeAPIClient(config: config)
        return try await client.fetchInfo()
    }

    // MARK: - Event Application (also callable directly from unit tests)

    public func apply(_ seqEvent: SequencedEvent) {
        if seqEvent.seq > latestSeq {
            latestSeq = seqEvent.seq
        }
        switch seqEvent.event {
        case .hello(let version, let host, let seq, let serverSettings):
            self.serverVersion = version
            self.hostName = host
            self.settings = serverSettings
            if seq > latestSeq { latestSeq = seq }
        case .resyncRequired:
            Task { [weak self] in
                await self?.refreshAll()
            }
        case .conversationUpdated(let conversation):
            upsertConversation(conversation)
        case .stepsAppended(let conversationId, let steps):
            if stepsByConversation[conversationId] != nil || selectedConversationId == conversationId {
                mergeSteps(conversationId: conversationId, incoming: steps)
            }
        case .approvalRequested(let approval):
            upsertApproval(approval)
        case .approvalResolved(let approvalId, _, let status, _):
            if let idx = approvals.firstIndex(where: { $0.id == approvalId }) {
                approvals[idx].status = status
            }
        case .hookActivity:
            break
        case .settingsUpdated(let newSettings):
            self.settings = newSettings
        case .pong(let seq):
            if seq > latestSeq { latestSeq = seq }
        }
    }

    private func handleSequencedEvent(_ ev: SequencedEvent) {
        apply(ev)
    }

    private func handleStatusChange(_ status: ConnectionStatus) {
        self.connectionStatus = status
    }

    private func syncFullSnapshot(using client: BridgeAPIClient) async throws {
        async let infoTask = client.fetchInfo()
        async let convTask = client.fetchConversations()
        async let apprTask = client.fetchApprovals()

        let (info, convs, apprs) = try await (infoTask, convTask, apprTask)
        self.hostName = info.hostName
        self.serverVersion = info.serverVersion
        self.settings = info.settings
        self.conversations = convs.conversations.sorted(by: { $0.lastUpdatedAt > $1.lastUpdatedAt })
        self.approvals = apprs.approvals
        self.latestSeq = max(info.latestSeq, max(convs.latestSeq, apprs.latestSeq))
        realtime?.updateCursor(self.latestSeq)
    }

    private func upsertConversation(_ conversation: ConversationSummary) {
        if let idx = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[idx] = conversation
        } else {
            conversations.append(conversation)
        }
        conversations.sort(by: { $0.lastUpdatedAt > $1.lastUpdatedAt })
    }

    private func upsertApproval(_ approval: ApprovalRequest) {
        if let idx = approvals.firstIndex(where: { $0.id == approval.id }) {
            approvals[idx] = approval
        } else {
            approvals.insert(approval, at: 0)
        }
    }

    private func mergeSteps(conversationId: String, incoming: [TranscriptStep]) {
        var map: [UInt64: TranscriptStep] = [:]
        for step in stepsByConversation[conversationId] ?? [] {
            map[step.stepIndex] = step
        }
        for step in incoming {
            map[step.stepIndex] = step
        }
        stepsByConversation[conversationId] = map.values.sorted(by: { $0.stepIndex < $1.stepIndex })
    }
}
