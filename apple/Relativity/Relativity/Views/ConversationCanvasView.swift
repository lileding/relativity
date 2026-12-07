import RelativityCore
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ConversationCanvasView: View {
    let manager: MultiHostManager
    let scopedId: ScopedSessionID
    var onToggleDiff: (() -> Void)? = nil
    var onRenameSession: (() -> Void)? = nil
    var onDeleteSession: (() -> Void)? = nil

    @State private var actionError: String?
    @State private var expandedRunIds: Set<String> = []
    @State private var expandedStepIds: Set<String> = []
    @State private var isPinnedToBottom: Bool = true
    @State private var viewportHeight: CGFloat = 0
    @State private var composerInsetHeight: CGFloat = 0
    @State private var readingColumnWidth: CGFloat = 0
    @State private var lastProgrammaticScrollAt: Date = .distantPast

    private var summary: SessionSummary? {
        manager.sessionSummary(for: scopedId)
    }

    private var items: [TimelineItem] {
        manager.timelines[scopedId] ?? []
    }

    private var projectedEntries: [ConversationTimelineEntry] {
        ConversationTimeline.project(items)
    }

    private var host: HostProfile? {
        manager.host(for: scopedId.hostId)
    }

    private var isHostOnline: Bool {
        manager.hostStates[scopedId.hostId]?.isConnected == true
    }

    private var scrollFollowToken: String {
        let last = items.last
        return "\(items.count):\(last?.lastSeq ?? 0):\(last?.text.count ?? 0)"
    }

    private var canvasBackgroundColor: Color {
        #if os(macOS)
        return Color(nsColor: .windowBackgroundColor)
        #else
        return Color(uiColor: .systemBackground)
        #endif
    }

    var body: some View {
        let entries = projectedEntries

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if entries.isEmpty {
                        ContentUnavailableView(
                            "Ready",
                            systemImage: "sparkles",
                            description: Text(summary?.cwd ?? "Start a turn below.")
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                    } else {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            let topGap = topSpacing(at: index, in: entries)
                            let isTrailingRun = index == entries.count - 1

                            entryView(
                                entry,
                                isTrailingRun: isTrailingRun
                            )
                            .padding(.top, topGap)
                        }
                    }

                    GeometryReader { anchorGeo in
                        Color.clear.preference(
                            key: TranscriptBottomMaxYKey.self,
                            value: anchorGeo.frame(in: .named("transcriptScroll")).maxY
                        )
                    }
                    .frame(height: 16)
                    .id("BOTTOM_ANCHOR")
                }
                .frame(maxWidth: RelativityLayout.transcriptMaxWidth, alignment: .leading)
                .background(
                    GeometryReader { colGeo in
                        Color.clear
                            .onAppear { readingColumnWidth = colGeo.size.width }
                            .onChange(of: colGeo.size.width) { _, newWidth in
                                readingColumnWidth = newWidth
                            }
                    }
                )
                .padding(.horizontal, RelativityLayout.transcriptHorizontalPadding)
                .padding(.top, 16)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .coordinateSpace(name: "transcriptScroll")
            .relativitySoftScrollEdges(.all)
            .background(
                GeometryReader { scrollGeo in
                    Color.clear
                        .onAppear { viewportHeight = scrollGeo.size.height }
                        .onChange(of: scrollGeo.size.height) { _, newHeight in
                            viewportHeight = newHeight
                        }
                }
            )
            .onPreferenceChange(TranscriptBottomMaxYKey.self) { maxY in
                guard viewportHeight > 0 else { return }
                let visibleBottom = max(viewportHeight - composerInsetHeight, 1)
                let overshoot = maxY - visibleBottom
                if overshoot <= 32 {
                    isPinnedToBottom = true
                } else if Date().timeIntervalSince(lastProgrammaticScrollAt) > 0.35 {
                    isPinnedToBottom = false
                }
            }
            .onChange(of: scrollFollowToken) { _, _ in
                guard isPinnedToBottom else { return }
                lastProgrammaticScrollAt = Date()
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if !isHostOnline {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.slash")
                        Text("\(host?.displayName ?? "Host") is offline — showing cached transcript")
                            .font(.caption)
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .relativityGlassCard(cornerRadius: 16, tint: .orange.opacity(0.18))
                    .padding(.top, 8)
                    .padding(.horizontal, RelativityLayout.transcriptHorizontalPadding)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    if !isPinnedToBottom && !entries.isEmpty {
                        HStack {
                            Spacer()
                            Button {
                                isPinnedToBottom = true
                                lastProgrammaticScrollAt = Date()
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                                }
                            } label: {
                                Label("Jump to latest", systemImage: "arrow.down")
                                    #if os(macOS)
                                    .font(.system(size: 12, weight: .medium))
                                    #else
                                    .font(.caption.weight(.medium))
                                    #endif
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                            .relativityGlassCard(cornerRadius: 16, interactive: true)
                            .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    if let actionError {
                        Text(actionError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .relativityGlassCard(cornerRadius: 12, tint: .red.opacity(0.15))
                    }

                    ComposerBarView(manager: manager, scopedId: scopedId, summary: summary)
                }
                .frame(maxWidth: RelativityLayout.transcriptMaxWidth)
                .padding(.horizontal, RelativityLayout.transcriptHorizontalPadding)
                .padding(.top, 6)
                .padding(.bottom, RelativityLayout.floatingComposerBottomPadding)
                .frame(maxWidth: .infinity, alignment: .center)
                .background(
                    GeometryReader { insetGeo in
                        Color.clear
                            .onAppear { composerInsetHeight = insetGeo.size.height }
                            .onChange(of: insetGeo.size.height) { _, newHeight in
                                composerInsetHeight = newHeight
                            }
                    }
                )
            }
        }
        .background {
            canvasBackgroundColor
                .ignoresSafeArea()
                .relativityBackgroundExtension()
        }
        .relativityFloatingToolbar()
        .navigationTitle(summary?.title ?? "Conversation")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 7) {
                    if let summary {
                        if summary.pendingApprovalCount > 0 || summary.runState == .waitingApproval {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 7, height: 7)
                        } else if summary.runState == .running {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                    Text(summary?.title ?? "Conversation")
                        #if os(macOS)
                        .font(.system(size: 13, weight: .semibold))
                        #else
                        .font(.subheadline.weight(.semibold))
                        #endif
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                #if os(macOS)
                .frame(maxWidth: 360)
                #else
                .frame(maxWidth: 240)
                #endif
                .relativityGlassCard(cornerRadius: 18, interactive: true)
                .shadow(color: .black.opacity(0.10), radius: 12, x: 0, y: 3)
            }
            .relativityHideSharedBackground()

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
                        Text("Harness: \(summary.harnessId)")
                        if let hostName = host?.displayName {
                            Text("Host: \(hostName)")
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
                    if let onRenameSession {
                        Button {
                            onRenameSession()
                        } label: {
                            Label("Rename Conversation...", systemImage: "pencil")
                        }
                        .disabled(!isHostOnline)
                    }
                    if let onDeleteSession {
                        Button(role: .destructive) {
                            onDeleteSession()
                        } label: {
                            Label("Delete Conversation...", systemImage: "trash")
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
            isPinnedToBottom = true
            await manager.openSession(scopedId)
        }
    }

    private func topSpacing(at index: Int, in entries: [ConversationTimelineEntry]) -> CGFloat {
        guard index > 0 else { return 0 }
        let current = entries[index]
        let previous = entries[index - 1]
        if case .message(let msg) = current, msg.role == .user {
            return 24
        }
        if case .activityRun = previous, case .message(let msg) = current, msg.role == .assistant {
            return 12
        }
        return 12
    }

    @ViewBuilder
    private func entryView(_ entry: ConversationTimelineEntry, isTrailingRun: Bool) -> some View {
        switch entry {
        case .message(let item):
            MessageEntryRow(
                item: item,
                readingColumnWidth: readingColumnWidth
            )
        case .activityRun(let run):
            ActivityRunView(
                run: run,
                isTrailingRun: isTrailingRun,
                runState: summary?.runState ?? .idle,
                pendingApprovalCount: summary?.pendingApprovalCount ?? 0,
                isHostOnline: isHostOnline,
                isExpanded: runExpansionBinding(for: run.id),
                expandedStepIds: $expandedStepIds
            )
        }
    }

    private func runExpansionBinding(for runId: String) -> Binding<Bool> {
        Binding(
            get: { expandedRunIds.contains(runId) },
            set: { expanded in
                if expanded {
                    expandedRunIds.insert(runId)
                } else {
                    expandedRunIds.remove(runId)
                }
            }
        )
    }
}

private struct TranscriptBottomMaxYKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct MessageEntryRow: View {
    let item: TimelineItem
    let readingColumnWidth: CGFloat

    private var maxBubbleWidth: CGFloat {
        #if os(macOS)
        let ratio: CGFloat = 0.78
        let fallback: CGFloat = 560
        #else
        let ratio: CGFloat = 0.88
        let fallback: CGFloat = 320
        #endif
        return readingColumnWidth > 40 ? readingColumnWidth * ratio : fallback
    }

    var body: some View {
        switch item.role {
        case .user:
            HStack {
                Spacer(minLength: 0)
                Text(item.text)
                    #if os(macOS)
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    #else
                    .font(.body)
                    #endif
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: maxBubbleWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(
                        Color.accentColor.opacity(0.12),
                        in: RoundedRectangle(
                            cornerRadius: RelativityLayout.userBubbleCornerRadius,
                            style: .continuous
                        )
                    )
            }

        case .assistant:
            MarkdownContentView(text: item.text)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .system:
            Text(item.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 4)

        case .thought, .tool:
            EmptyView()
        }
    }
}

private struct ActivityRunView: View {
    @Environment(\.displayScale) private var displayScale

    let run: ActivityRun
    let isTrailingRun: Bool
    let runState: SessionRunState
    let pendingApprovalCount: Int
    let isHostOnline: Bool
    @Binding var isExpanded: Bool
    @Binding var expandedStepIds: Set<String>

    private var isLiveRun: Bool {
        isTrailingRun && (runState == .running || runState == .waitingApproval || pendingApprovalCount > 0)
    }

    private var isWaitingApproval: Bool {
        isTrailingRun && (runState == .waitingApproval || pendingApprovalCount > 0)
    }

    private var isLiveWorking: Bool {
        isTrailingRun && isHostOnline && runState == .running && !isWaitingApproval
    }

    private var stepWord: String {
        run.stepCount == 1 ? "step" : "steps"
    }

    private var primarySummaryText: String {
        if isWaitingApproval {
            return "Approval needed"
        }
        if isTrailingRun && !isHostOnline && runState == .running {
            if let last = run.latestActiveItem {
                let (title, _) = ConversationTimeline.readableStepTitle(for: last)
                return "Offline · \(title)"
            }
            return "Offline · \(run.stepCount) \(stepWord)"
        }
        if isLiveWorking {
            if run.activeToolCount > 0, let active = run.latestActiveItem {
                let (title, _) = ConversationTimeline.readableStepTitle(for: active)
                return "Working · \(title)"
            }
            if run.items.last?.role == .thought {
                return "Thinking..."
            }
            let done = run.completedToolCount
            if done > 0 {
                return "Working · \(done) \(done == 1 ? "step" : "steps") finished"
            }
            return "Working..."
        }
        if isTrailingRun && runState == .crashed {
            return "Interrupted · \(run.stepCount) \(stepWord)"
        }
        if run.failedToolCount > 0 {
            return "\(run.stepCount) \(stepWord) · \(run.failedToolCount) failed"
        }
        return "\(run.stepCount) \(stepWord)"
    }

    private var activeSubtitleText: String? {
        guard isLiveWorking || isWaitingApproval else { return nil }
        let tools = run.toolItems
        guard !tools.isEmpty else { return nil }
        var parts: [String] = []
        if run.completedToolCount > 0 {
            parts.append("\(run.completedToolCount) finished")
        }
        if run.activeToolCount > 0 {
            parts.append("\(run.activeToolCount) active")
        }
        if run.failedToolCount > 0 {
            parts.append("\(run.failedToolCount) failed")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var hairlineWidth: CGFloat {
        1.0 / max(displayScale, 1.0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)

                    leadingStatusIcon

                    VStack(alignment: .leading, spacing: 2) {
                        Text(primarySummaryText)
                            #if os(macOS)
                            .font(.system(size: 13, weight: isLiveWorking || isWaitingApproval ? .medium : .regular))
                            #else
                            .font(.subheadline.weight(isLiveWorking || isWaitingApproval ? .medium : .regular))
                            #endif
                            .foregroundStyle(isWaitingApproval ? AnyShapeStyle(.orange) : (isLiveWorking ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)))
                            .lineLimit(1)

                        if let subtitle = activeSubtitleText {
                            Text(subtitle)
                                #if os(macOS)
                                .font(.system(size: 11))
                                #else
                                .font(.caption)
                                #endif
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    if isLiveWorking, let startedAt = run.startedAt {
                        LiveElapsedView(startedAt: startedAt)
                    } else if run.failedToolCount > 0 && !isLiveWorking {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(.red.opacity(0.85))
                    }
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                HStack(alignment: .top, spacing: 10) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: hairlineWidth)
                        .padding(.leading, 5)

                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(run.items) { step in
                            ActivityStepView(
                                item: step,
                                isLiveSession: isLiveRun && isHostOnline,
                                isExpanded: stepExpansionBinding(for: step.id)
                            )
                        }
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }

    @ViewBuilder
    private var leadingStatusIcon: some View {
        if isWaitingApproval {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
        } else if isLiveWorking {
            ProgressView()
                .controlSize(.mini)
        } else if isTrailingRun && !isHostOnline && runState == .running {
            Image(systemName: "wifi.slash")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        } else if isTrailingRun && runState == .crashed {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11))
                .foregroundStyle(.red)
        }
    }

    private func stepExpansionBinding(for stepId: String) -> Binding<Bool> {
        Binding(
            get: { expandedStepIds.contains(stepId) },
            set: { expanded in
                if expanded {
                    expandedStepIds.insert(stepId)
                } else {
                    expandedStepIds.remove(stepId)
                }
            }
        )
    }
}

private struct LiveElapsedView: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
            let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
            Text(formatElapsed(elapsed))
                #if os(macOS)
                .font(.system(size: 11, design: .monospaced))
                #else
                .font(.caption.monospacedDigit())
                #endif
                .foregroundStyle(.secondary)
        }
    }

    private func formatElapsed(_ seconds: Int) -> String {
        let hrs = seconds / 3600
        let mins = (seconds % 3600) / 60
        let secs = seconds % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

private struct ActivityStepView: View {
    @Environment(\.displayScale) private var displayScale

    let item: TimelineItem
    let isLiveSession: Bool
    @Binding var isExpanded: Bool

    private var stepInfo: (title: String, detail: String?) {
        ConversationTimeline.readableStepTitle(for: item)
    }

    private var hasDetails: Bool {
        if item.role == .thought {
            return !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let tc = item.toolCall else { return false }
        return tc.rawInput != nil || tc.rawOutput != nil || tc.diffText != nil
    }

    private var stepSymbol: String {
        if item.role == .thought {
            return "brain"
        }
        guard let tc = item.toolCall else {
            return "circle"
        }
        let kind = tc.kind?.lowercased() ?? ""
        let name = tc.name.lowercased()
        if kind == "read" || name.contains("read") || name.contains("view") || (tc.title?.hasPrefix("File ") ?? false) {
            return "doc.text"
        }
        if kind == "edit" || kind == "write" || name.contains("edit") || name.contains("write") || name.contains("replace") {
            return "pencil"
        }
        if kind == "execute" || name.contains("command") || name.contains("bash") || name.contains("shell") || name.contains("exec") {
            return "terminal"
        }
        if kind == "search" || name.contains("search") || name.contains("grep") || name.contains("find") || name.contains("glob") {
            return "magnifyingglass"
        }
        return "wrench"
    }

    private var hairlineWidth: CGFloat {
        1.0 / max(displayScale, 1.0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: stepSymbol)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 18)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Button {
                            guard hasDetails else { return }
                            withAnimation(.easeOut(duration: 0.14)) {
                                isExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(stepInfo.title)
                                    #if os(macOS)
                                    .font(.system(size: 13, weight: .medium))
                                    #else
                                    .font(.callout.weight(.medium))
                                    #endif
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if hasDetails {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                }
                            }
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 6)

                        stepStatusTrailing
                    }

                    if let detail = stepInfo.detail, !detail.isEmpty {
                        Text(detail)
                            #if os(macOS)
                            .font(.system(size: 12, design: .monospaced))
                            #else
                            .font(.caption.monospaced())
                            #endif
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(isExpanded ? nil : 2)
                    }
                }
            }

            if isExpanded {
                expandedDetailBlock
                    .padding(.leading, 24)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var stepStatusTrailing: some View {
        if let tc = item.toolCall {
            switch tc.status {
            case "completed":
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.green)
                    .accessibilityLabel("Completed")
            case "failed":
                HStack(spacing: 4) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                    Text("failed")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.red)
            default:
                if isLiveSession {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(tc.status == "pending" ? "pending" : "running")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(tc.status)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var expandedDetailBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.role == .thought {
                Text(item.text)
                    #if os(macOS)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    #else
                    .font(.callout)
                    #endif
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else if let tc = item.toolCall {
                if let rawInput = tc.rawInput {
                    detailSection(label: "Input", text: rawInput.prettyPrinted)
                }
                if let rawOutput = tc.rawOutput {
                    detailSection(label: "Output", text: rawOutput.prettyPrinted)
                }
                if let diffText = tc.diffText {
                    detailSection(label: "Diff", text: diffText)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: hairlineWidth)
        )
    }

    private func detailSection(label: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: true) {
                Text(text)
                    #if os(macOS)
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(2)
                    #else
                    .font(.caption.monospaced())
                    #endif
                    .textSelection(.enabled)
            }
        }
    }
}
