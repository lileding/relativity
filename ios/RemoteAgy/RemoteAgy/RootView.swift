import RemoteAgyCore
import SwiftUI

struct RootView: View {
    @Bindable var store: RemoteAgyStore
    @Binding var hasCredentials: Bool
    @State private var showingSettings = false
    @State private var activeApproval: ApprovalRequest?

    var body: some View {
        Group {
            if !hasCredentials {
                ConnectionSettingsView(
                    store: store,
                    isOnboarding: true,
                    onConnected: {
                        hasCredentials = true
                    }
                )
            } else {
                NavigationSplitView {
                    ConversationListView(
                        store: store,
                        showingSettings: $showingSettings
                    )
                } detail: {
                    if let selectedId = store.selectedConversationId {
                        ConversationDetailView(
                            store: store,
                            conversationId: selectedId,
                            activeApproval: $activeApproval
                        )
                    } else {
                        ContentUnavailableView(
                            "选择一个 Antigravity 会话",
                            systemImage: "bubble.left.and.bubble.right",
                            description: Text("在左侧选择桌面端会话，实时查看执行过程并远程审批工具权限。")
                        )
                    }
                }
                .overlay(alignment: .top) {
                    if let firstPending = store.pendingApprovals.first {
                        GlobalApprovalBanner(
                            approval: firstPending,
                            pendingCount: store.pendingApprovals.count,
                            onInspect: {
                                store.selectedConversationId = firstPending.conversationId
                                activeApproval = firstPending
                            },
                            onAllow: {
                                Task {
                                    await store.decideApproval(id: firstPending.id, decision: .allow)
                                }
                            },
                            onDeny: {
                                Task {
                                    await store.decideApproval(id: firstPending.id, decision: .deny)
                                }
                            }
                        )
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .sheet(isPresented: $showingSettings) {
                    NavigationStack {
                        ConnectionSettingsView(
                            store: store,
                            isOnboarding: false,
                            onConnected: {
                                hasCredentials = true
                                showingSettings = false
                            },
                            onDisconnect: {
                                KeychainStore.clearCredentials()
                                store.disconnect()
                                hasCredentials = false
                                showingSettings = false
                            }
                        )
                    }
                }
                .sheet(item: $activeApproval) { approval in
                    ApprovalSheetView(store: store, approval: approval)
                }
            }
        }
    }
}

private struct GlobalApprovalBanner: View {
    let approval: ApprovalRequest
    let pendingCount: Int
    let onInspect: () -> Void
    let onAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    pendingCount > 1 ? "待远程审批 (\(pendingCount))" : "待远程审批",
                    systemImage: "exclamationmark.shield.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)

                Spacer()

                Button("详情", action: onInspect)
                    .font(.caption.weight(.medium))
            }

            Text("\(approval.toolName): \(approval.toolArgs.singleLineSummary)")
                .font(.caption)
                .lineLimit(2)
                .foregroundStyle(.primary)

            HStack(spacing: 10) {
                Button(role: .destructive, action: onDeny) {
                    Label("拒绝", systemImage: "xmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(action: onAllow) {
                    Label("允许执行", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.orange.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
    }
}
