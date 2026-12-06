import RemoteAgyCore
import SwiftUI

struct ConversationDetailView: View {
    @Bindable var store: RemoteAgyStore
    let conversationId: String
    @Binding var activeApproval: ApprovalRequest?

    @State private var followUpText = ""
    @State private var autoFollow = true

    private var conversation: ConversationSummary? {
        store.conversations.first(where: { $0.id == conversationId })
    }

    private var steps: [TranscriptStep] {
        store.stepsByConversation[conversationId] ?? []
    }

    private var pendingApprovals: [ApprovalRequest] {
        store.pendingApprovals(for: conversationId)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if steps.isEmpty && store.isLoadingSteps {
                            ProgressView("加载会话轨迹…")
                                .frame(maxWidth: .infinity, minHeight: 200)
                        } else if steps.isEmpty {
                            ContentUnavailableView(
                                "暂无记录",
                                systemImage: "text.bubble",
                                description: Text("等待 Antigravity Desktop 写入 transcript.jsonl…")
                            )
                        } else {
                            ForEach(steps) { step in
                                StepCardView(step: step)
                                    .id(step.stepIndex)
                            }
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("bottom-anchor")
                    }
                    .padding()
                }
                .simultaneousGesture(
                    DragGesture().onChanged { _ in
                        autoFollow = false
                    }
                )
                .overlay(alignment: .bottomTrailing) {
                    if !autoFollow {
                        Button {
                            autoFollow = true
                            withAnimation {
                                proxy.scrollTo("bottom-anchor", anchor: .bottom)
                            }
                        } label: {
                            Label("跳到最新", systemImage: "arrow.down.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.ultraThickMaterial, in: Capsule())
                                .shadow(radius: 4)
                        }
                        .padding()
                    }
                }
                .onChange(of: steps.count) { _, _ in
                    if autoFollow {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("bottom-anchor", anchor: .bottom)
                        }
                    }
                }
            }

            if let pending = pendingApprovals.first {
                StickyApprovalBar(
                    approval: pending,
                    onInspect: { activeApproval = pending },
                    onAllow: {
                        Task { await store.decideApproval(id: pending.id, decision: .allow) }
                    },
                    onDeny: {
                        Task { await store.decideApproval(id: pending.id, decision: .deny) }
                    }
                )
            }

            BottomActionBar(
                conversation: conversation,
                followUpText: $followUpText,
                onQueueFollowUp: {
                    let msg = followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !msg.isEmpty else { return }
                    Task {
                        if await store.queueFollowUp(conversationId: conversationId, message: msg) {
                            followUpText = ""
                        }
                    }
                },
                onCancelFollowUp: {
                    Task { await store.cancelFollowUp(conversationId: conversationId) }
                }
            )
        }
        .navigationTitle(conversation?.title ?? "会话详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let conv = conversation {
                    RunStatePill(state: conv.runState, pendingCount: conv.pendingApprovalCount)
                }
            }
        }
        .task(id: conversationId) {
            autoFollow = true
            await store.loadSteps(conversationId: conversationId)
        }
    }
}

private struct StepCardView: View {
    let step: TranscriptStep
    @State private var showThinking = false
    @State private var showTools = false
    @State private var showToolResult = false

    var body: some View {
        switch step.role {
        case .user:
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(step.content ?? "")
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    Text("#\(step.stepIndex) · \(step.createdAt)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.blue)
                    Text(step.model ?? "Antigravity")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let out = step.outputTokens {
                        Text("\(out) tok")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                if let thinking = step.thinking, !thinking.isEmpty {
                    DisclosureGroup(isExpanded: $showThinking) {
                        Text(thinking)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(.top, 4)
                    } label: {
                        Label("思考过程", systemImage: "brain")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                }

                if let content = step.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MarkdownContentView(markdown: content)
                }

                if !step.toolCalls.isEmpty {
                    DisclosureGroup(isExpanded: $showTools) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(step.toolCalls) { tc in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(tc.name)
                                        .font(.caption.monospaced().weight(.semibold))
                                        .foregroundStyle(.orange)
                                    Text(tc.args.prettyPrinted)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        Label("调用工具 (\(step.toolCalls.count))", systemImage: "wrench.and.screwdriver")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    .padding(10)
                    .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

        case .toolResult, .system:
            DisclosureGroup(isExpanded: $showToolResult) {
                Text(step.content ?? "(empty)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.top, 6)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: step.role == .system ? "gear" : "terminal")
                        .font(.caption)
                    Text(step.role == .system ? "系统事件 #\(step.stepIndex)" : "工具返回 #\(step.stepIndex)")
                        .font(.caption.weight(.medium))
                    if step.truncated {
                        Text("已截断")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

private struct StickyApprovalBar: View {
    let approval: ApprovalRequest
    let onInspect: () -> Void
    let onAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("等待你审批：\(approval.toolName)", systemImage: "hand.raised.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Spacer()
                Button("完整参数", action: onInspect)
                    .font(.caption.weight(.medium))
            }

            Text(approval.toolArgs.singleLineSummary)
                .font(.caption.monospaced())
                .lineLimit(2)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button(role: .destructive, action: onDeny) {
                    Label("拒绝", systemImage: "xmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(action: onAllow) {
                    Label("允许执行", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(.ultraThickMaterial)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct BottomActionBar: View {
    let conversation: ConversationSummary?
    @Binding var followUpText: String
    let onQueueFollowUp: () -> Void
    let onCancelFollowUp: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Divider()
            if let conv = conversation, conv.runState != .idle {
                if conv.hasQueuedFollowUp {
                    HStack {
                        Label("已排队一条追问（将在本轮结束时通过 Stop Hook 自动接力）", systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(.blue)
                        Spacer()
                        Button("撤销", role: .destructive, action: onCancelFollowUp)
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                } else {
                    HStack(spacing: 8) {
                        TextField("排队追问（本轮结束时自动继续）…", text: $followUpText)
                            .textFieldStyle(.roundedBorder)
                        Button(action: onQueueFollowUp) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title2)
                        }
                        .disabled(followUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("官方 Desktop 接口目前支持实时轨迹监控、远程工具审批与运行期 Stop Hook 接力；已 Idle 会话请在 Mac 桌面端唤醒。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
        }
        .background(.bar)
    }
}
