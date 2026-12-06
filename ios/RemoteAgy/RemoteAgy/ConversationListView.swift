import RemoteAgyCore
import SwiftUI

struct ConversationListView: View {
    @Bindable var store: RemoteAgyStore
    @Binding var showingSettings: Bool
    @State private var searchText = ""
    @State private var activeOnly = false

    private var filteredConversations: [ConversationSummary] {
        store.conversations.filter { conv in
            if activeOnly && conv.runState == .idle && conv.pendingApprovalCount == 0 {
                return false
            }
            guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return true
            }
            let query = searchText.lowercased()
            return conv.title.lowercased().contains(query)
                || conv.preview.lowercased().contains(query)
                || (conv.workspacePath?.lowercased().contains(query) ?? false)
        }
    }

    var body: some View {
        List(selection: $store.selectedConversationId) {
            Section {
                Picker("筛选", selection: $activeOnly) {
                    Text("全部会话").tag(false)
                    Text("运行中 / 待审批").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                .listRowBackground(Color.clear)
            }

            if filteredConversations.isEmpty {
                ContentUnavailableView(
                    activeOnly ? "暂无活跃会话" : "暂无会话",
                    systemImage: "tray",
                    description: Text("请确认 Antigravity Desktop 已开启，且 Bridge 正在监听 ~/.gemini/antigravity/brain")
                )
            } else {
                ForEach(filteredConversations) { conv in
                    NavigationLink(value: conv.id) {
                        ConversationRow(conversation: conv)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Antigravity")
        .searchable(text: $searchText, prompt: "搜索会话标题、摘要或工作区")
        .refreshable {
            await store.refreshAll()
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                ConnectionBadge(status: store.connectionStatus, hostName: store.hostName)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
    }
}

private struct ConnectionBadge: View {
    let status: ConnectionStatus
    let hostName: String

    private var dotColor: Color {
        switch status {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .disconnected, .error: return .red
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            Text(status == .connected && !hostName.isEmpty ? hostName : status.label)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.secondary.opacity(0.14), in: Capsule())
    }
}

private struct ConversationRow: View {
    let conversation: ConversationSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                RunStatePill(state: conversation.runState, pendingCount: conversation.pendingApprovalCount)
                Text(conversation.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(relativeTime(from: conversation.lastUpdatedAt))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(conversation.preview)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            HStack(spacing: 8) {
                if let ws = conversation.workspacePath, !ws.isEmpty {
                    Label(URL(fileURLWithPath: ws).lastPathComponent, systemImage: "folder")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let model = conversation.model, !model.isEmpty {
                    Text(model)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.blue.opacity(0.1), in: Capsule())
                        .foregroundStyle(.blue)
                }
                Spacer()
                Text("\(conversation.stepCount) steps")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }

    private func relativeTime(from iso: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        guard let date else { return "" }
        let rel = RelativeDateTimeFormatter()
        rel.unitsStyle = .abbreviated
        return rel.localizedString(for: date, relativeTo: Date())
    }
}

struct RunStatePill: View {
    let state: RunState
    let pendingCount: Int

    var body: some View {
        switch state {
        case .waitingApproval:
            Label(pendingCount > 0 ? "待审批 \(pendingCount)" : "待审批", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.orange.opacity(0.18), in: Capsule())
                .foregroundStyle(.orange)
        case .running:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("运行中")
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.green.opacity(0.16), in: Capsule())
            .foregroundStyle(.green)
        case .idle:
            Circle()
                .fill(.secondary.opacity(0.45))
                .frame(width: 7, height: 7)
        }
    }
}
