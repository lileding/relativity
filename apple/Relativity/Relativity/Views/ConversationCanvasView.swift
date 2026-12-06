import RelativityCore
import SwiftUI

struct ConversationCanvasView: View {
    let manager: MultiHostManager
    let scopedId: ScopedSessionID
    var onToggleDiff: (() -> Void)? = nil

    @State private var showCleanupConfirm = false
    @State private var showForceCleanupConfirm = false
    @State private var dirtyFilesAlert: [String] = []
    @State private var actionError: String?

    private var summary: SessionSummary? {
        manager.sessionSummary(for: scopedId)
    }

    private var items: [TimelineItem] {
        manager.timelines[scopedId] ?? []
    }

    private var host: HostProfile? {
        manager.host(for: scopedId.hostId)
    }

    private var isHostOnline: Bool {
        manager.hostStates[scopedId.hostId]?.isConnected == true
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isHostOnline {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.slash")
                    Text("\(host?.displayName ?? "Host") is offline — showing cached transcript")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.14))
                .foregroundStyle(.orange)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if items.isEmpty {
                            ContentUnavailableView(
                                "Ready",
                                systemImage: "sparkles",
                                description: Text(summary?.cwd ?? "Start a turn below.")
                            )
                            .padding(.top, 48)
                        } else {
                            ForEach(items) { item in
                                TimelineItemRow(item: item)
                                    .id(item.id)
                            }
                        }
                        Color.clear.frame(height: 1).id("BOTTOM_ANCHOR")
                    }
                    .padding()
                    .padding(.bottom, 8)
                }
                .onChange(of: items.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 6) {
                    if let actionError {
                        Text(actionError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    ComposerBarView(manager: manager, scopedId: scopedId, summary: summary)
                }
                .frame(maxWidth: 800)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle(summary?.title ?? "Conversation")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let summary, summary.sessionKind == .workspace, let onToggleDiff {
                    Button(action: onToggleDiff) {
                        Label("Diff", systemImage: "sidebar.right")
                    }
                    .help("Toggle Diff Inspector")
                    .disabled(!isHostOnline)
                }

                Menu {
                    if let summary {
                        Text("Mode: \(summary.executionMode.rawValue)")
                        if let branch = summary.worktreeBranch {
                            Text("Branch: \(branch)")
                        }
                        Text("CWD: \(summary.cwd)")
                        Divider()
                        Button {
                            PlatformClipboard.copy(summary.cwd)
                        } label: {
                            Label("Copy Working Directory", systemImage: "doc.on.doc")
                        }
                    }
                    Divider()
                    if summary?.executionMode == .worktree {
                        Button("Close & Cleanup Worktree", role: .destructive) {
                            showCleanupConfirm = true
                        }
                        .disabled(!isHostOnline)
                    } else {
                        Button("Close Conversation", role: .destructive) {
                            Task { try? await manager.closeSession(scopedId) }
                        }
                        .disabled(!isHostOnline)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
            }
        }
        .task(id: scopedId) {
            await manager.openSession(scopedId)
        }
        .confirmationDialog(
            "Close and remove managed worktree?",
            isPresented: $showCleanupConfirm,
            titleVisibility: .visible
        ) {
            Button("Remove Worktree & Branch", role: .destructive) {
                Task { await attemptWorktreeCleanup(force: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(summary?.worktreeBranch ?? summary?.cwd ?? "")
        }
        .alert("Uncommitted Changes Detected", isPresented: $showForceCleanupConfirm) {
            Button("Force Remove Anyway", role: .destructive) {
                Task { await attemptWorktreeCleanup(force: true) }
            }
            Button("Keep Worktree", role: .cancel) {}
        } message: {
            Text(dirtyFilesAlert.joined(separator: "\n"))
        }
    }

    private func attemptWorktreeCleanup(force: Bool) async {
        guard let conn = manager.connection(for: scopedId.hostId) else { return }
        do {
            try await conn.cleanupWorktree(sessionId: scopedId.sessionId, deleteBranch: true, force: force)
            try? await manager.closeSession(scopedId)
        } catch let HostConnectionError.rpc(err) where err.code == -32010 {
            if let files = err.data?["dirtyFiles"]?.arrayValue?.compactMap(\.stringValue) {
                dirtyFilesAlert = files
            } else {
                dirtyFilesAlert = ["Worktree has uncommitted changes."]
            }
            showForceCleanupConfirm = true
        } catch {
            actionError = error.localizedDescription
        }
    }
}

private struct TimelineItemRow: View {
    let item: TimelineItem
    @State private var isExpanded = false

    var body: some View {
        switch item.role {
        case .user:
            HStack {
                Spacer(minLength: 36)
                #if os(macOS)
                Text(item.text)
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
                #else
                Text(item.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
                #endif
            }

        case .assistant:
            MarkdownContentView(text: item.text)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .thought:
            DisclosureGroup(isExpanded: $isExpanded) {
                #if os(macOS)
                Text(item.text)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                #else
                Text(item.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                #endif
            } label: {
                #if os(macOS)
                Label("Thinking", systemImage: "brain")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                #else
                Label("Thinking", systemImage: "brain")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                #endif
            }
            .tint(.secondary)
            .padding(10)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))

        case .tool:
            if let tc = item.toolCall {
                DisclosureGroup(isExpanded: $isExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let rawInput = tc.rawInput {
                            #if os(macOS)
                            Text("Input")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(rawInput.prettyPrinted)
                                .font(.system(size: 13, design: .monospaced))
                                .lineSpacing(2)
                                .textSelection(.enabled)
                            #else
                            Text("Input")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(rawInput.prettyPrinted)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                            #endif
                        }
                        if let rawOutput = tc.rawOutput {
                            #if os(macOS)
                            Text("Output")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(rawOutput.prettyPrinted)
                                .font(.system(size: 13, design: .monospaced))
                                .lineSpacing(2)
                                .textSelection(.enabled)
                            #else
                            Text("Output")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(rawOutput.prettyPrinted)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                            #endif
                        }
                        if let diffText = tc.diffText {
                            #if os(macOS)
                            Text("Diff")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(diffText)
                                .font(.system(size: 13, design: .monospaced))
                                .lineSpacing(2)
                                .textSelection(.enabled)
                            #else
                            Text("Diff")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(diffText)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                            #endif
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    HStack(spacing: 8) {
                        toolStatusIcon(tc.status)
                        #if os(macOS)
                        Text(tc.title ?? tc.name)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                        Spacer()
                        Text(tc.status)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        #else
                        Text(tc.title ?? tc.name)
                            .font(.caption.monospaced().weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Text(tc.status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        #endif
                    }
                }
                .tint(.secondary)
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            }

        case .system:
            Text(item.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    @ViewBuilder
    private func toolStatusIcon(_ status: String) -> some View {
        switch status {
        case "completed":
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "failed":
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case "pending":
            Image(systemName: "clock.fill").foregroundStyle(.orange)
        default:
            ProgressView().controlSize(.mini)
        }
    }
}
