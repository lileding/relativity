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

    @Environment(\.relativityFontScale) private var fontScale
    #if os(macOS)
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(RelativityFontScale.storageKey) private var storedFontScale: Double = RelativityFontScale.defaultScale
    #endif

    @State private var actionError: String?
    #if os(macOS)
    @State private var jump = 0
    @State private var question: AskQuestionPrompt?
    @State private var file: ReadFileResponse?
    #else
    @State private var expandedRunIds: Set<String> = []
    @State private var expandedStepIds: Set<String> = []
    @State private var lastProgrammaticScrollAt: Date = .distantPast

    #endif
    @State private var isPinnedToBottom = true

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

    private var conversationSubtitle: String {
        let hostName = host?.displayName ?? scopedId.hostId
        guard let summary else { return hostName }
        if summary.sessionKind == .workspace {
            let suffix = URL(fileURLWithPath: summary.cwd).lastPathComponent
            if !suffix.isEmpty {
                return "\(hostName) - \(suffix)"
            }
        }
        return hostName
    }

    #if os(macOS)
    private func handleAction(_ action: TranscriptWebView.Action) {
        switch action {
        case .pinned(let pinned): isPinnedToBottom = pinned
        case .copy(let text): PlatformClipboard.copy(text)
        case .link(let url):
            if !NSWorkspace.shared.open(url) { actionError = "Could not open link." }
        case .diff: onToggleDiff?()
        case .question(let prompt): question = prompt
        case .error(let message): actionError = message
        case .file(let path):
            guard let connection = manager.connection(for: scopedId.hostId), let summary else {
                actionError = "Host disconnected."
                return
            }
            Task {
                do {
                    file = try await connection.readFile(cwd: summary.cwd, path: path)
                } catch {
                    actionError = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private var transcript: some View {
        VStack(spacing: 0) {
            offlineNotice
            TranscriptWebView(entries: projectedEntries, scale: fontScale, online: isHostOnline,
                              state: summary?.runState ?? .idle, jump: jump, onAction: handleAction)
                .id(scopedId)
            composerContent()
        }
        .sheet(item: $question) { prompt in
            VStack(alignment: .trailing) {
                Button("Close") { question = nil }.keyboardShortcut(.cancelAction)
                ScrollView {
                    AskQuestionCardView(prompt: prompt, isHostOnline: isHostOnline) { answer in
                        guard case .questionPrompt(let active) = projectedEntries.first(where: { $0.id == "ask:" + prompt.id }),
                              !active.isResolved else { throw QuestionError.alreadyAnswered }
                        try await manager.sendPrompt(to: scopedId, text: answer)
                        question = nil
                    }
                }
            }
            .padding().frame(width: 560, height: 450)
        }
        .sheet(isPresented: Binding(get: { file != nil }, set: { if !$0 { file = nil } })) {
            if let file {
                VStack {
                    HStack {
                        Text(file.path).font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Done") { self.file = nil }.keyboardShortcut(.cancelAction)
                    }
                    if file.truncated { Text("Preview truncated").foregroundStyle(.secondary) }
                    ScrollView([.horizontal, .vertical]) {
                        Text(verbatim: file.content).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }.padding().frame(minWidth: 620, minHeight: 460)
            }
        }
    }

    private enum QuestionError: LocalizedError {
        case alreadyAnswered
        var errorDescription: String? { "This question is no longer active." }
    }
    #else
    private var scrollFollowToken: String {
        let last = items.last
        return "\(items.count):\(last?.lastSeq ?? 0):\(last?.text.count ?? 0)"
    }

    #endif

    private var canvasBackgroundColor: Color {
        #if os(macOS)
        return colorScheme == .dark ? Color(red: 21 / 255, green: 22 / 255, blue: 25 / 255) : .white
        #else
        return Color(uiColor: .systemBackground)
        #endif
    }

    #if os(iOS)
    private var transcript: some View {
        let entries = projectedEntries

        return ScrollViewReader { proxy in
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

                    Color.clear
                        .frame(height: 16)
                        .id("BOTTOM_ANCHOR")
                        .onAppear {
                            isPinnedToBottom = true
                        }
                        .onDisappear {
                            if #unavailable(iOS 18.0, macOS 15.0) {
                                if Date().timeIntervalSince(lastProgrammaticScrollAt) > 0.35 {
                                    isPinnedToBottom = false
                                }
                            }
                        }
                }
                .frame(maxWidth: RelativityLayout.transcriptMaxWidth, alignment: .leading)
                .padding(.horizontal, RelativityLayout.transcriptHorizontalPadding)
                .padding(.top, 16)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .relativityAutomaticScrollEdges(.top)
            .relativitySoftScrollEdges(.bottom)
            .relativityBottomPinDetector { nearBottom in
                if nearBottom {
                    if !isPinnedToBottom {
                        isPinnedToBottom = true
                    }
                } else if Date().timeIntervalSince(lastProgrammaticScrollAt) > 0.35 {
                    if isPinnedToBottom {
                        isPinnedToBottom = false
                    }
                }
            }
            .onChange(of: scrollFollowToken) { _, _ in
                guard isPinnedToBottom else { return }
                lastProgrammaticScrollAt = Date()
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { offlineNotice }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerContent { proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom) }
            }
        }
    }
    #endif

    @ViewBuilder
    private var offlineNotice: some View {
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

    private func composerContent(jumpToLatest: (() -> Void)? = nil) -> some View {
        VStack(spacing: 8) {
            if !isPinnedToBottom && !items.isEmpty {
                HStack {
                    Spacer()
                    Button {
                        isPinnedToBottom = true
                        #if os(macOS)
                        jump += 1
                        #else
                        lastProgrammaticScrollAt = Date()
                        withAnimation(.easeOut(duration: 0.2)) {
                            jumpToLatest?()
                        }
                        #endif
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
    }

    var body: some View {
        transcript
        #if os(iOS)
        .overlay(alignment: .top) {
            if #unavailable(iOS 26.0) {
                TopTitleBarBlurBackdrop()
                    .allowsHitTesting(false)
            }
        }
        #endif
        .background {
            canvasBackgroundColor
                .ignoresSafeArea()
                .relativityBackgroundExtension()
        }
        .relativityFloatingToolbar()
        .navigationTitle(summary?.title ?? "Conversation")
        .relativityNavigationSubtitle(conversationSubtitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            if #available(iOS 27.0, *) {
                if let summary, summary.sessionKind == .workspace, let onToggleDiff {
                    ToolbarItem(placement: .topBarPinnedTrailing) {
                        Button(action: onToggleDiff) {
                            Label("Diff", systemImage: "sidebar.right")
                        }
                        .disabled(!isHostOnline)
                    }
                }

                ToolbarOverflowMenu {
                    sessionOverflowMenuContents
                }
            } else {
                legacyToolbarItems
            }
            #else
            legacyToolbarItems
            #endif
        }
        .task(id: scopedId) {
            isPinnedToBottom = true
            await manager.openSession(scopedId)
        }
    }

    @ToolbarContentBuilder
    private var legacyToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            #if os(macOS)
            if let branch = summary?.worktreeBranch, !branch.isEmpty {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .labelStyle(.titleAndIcon).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 180)
            }
            #endif
            if let summary, summary.sessionKind == .workspace, let onToggleDiff {
                Button(action: onToggleDiff) {
                    Label("Diff", systemImage: "sidebar.right")
                }
                .help("Toggle Diff Inspector")
                .disabled(!isHostOnline)
            }

            Menu {
                sessionOverflowMenuContents
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)


        }
    }

    @ViewBuilder
    private var sessionOverflowMenuContents: some View {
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
        Button {
            Task { await manager.openSession(scopedId) }
        } label: {
            Label("Reload Session", systemImage: "arrow.clockwise")
        }
        Divider()
        #if os(macOS)
        Menu("Text Size (\(RelativityFontScale.percentageLabel(storedFontScale)))") {
            Button("Zoom In") {
                storedFontScale = RelativityFontScale.zoomIn(storedFontScale)
            }
            .disabled(RelativityFontScale.clamped(storedFontScale) >= RelativityFontScale.maxScale)

            Button("Zoom Out") {
                storedFontScale = RelativityFontScale.zoomOut(storedFontScale)
            }
            .disabled(RelativityFontScale.clamped(storedFontScale) <= RelativityFontScale.minScale)

            Button("Reset to 100%") {
                storedFontScale = RelativityFontScale.defaultScale
            }
            .disabled(RelativityFontScale.isDefault(storedFontScale))
        }
        Divider()
        #endif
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
    }

    #if os(iOS)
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
            MessageEntryRow(item: item, fontScale: fontScale)
                .equatable()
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
        case .questionPrompt(let prompt):
            AskQuestionCardView(
                prompt: prompt,
                isHostOnline: isHostOnline
            ) { answerText in
                try await manager.sendPrompt(to: scopedId, text: answerText)
            }
            .id(prompt.id)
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
    #endif
}

#if os(iOS)
private struct TopTitleBarBlurBackdrop: View {
    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0.0),
                        .init(color: .black, location: 0.72),
                        .init(color: .black.opacity(0.55), location: 0.88),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            #if os(macOS)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.primary.opacity(0.06))
                    .frame(height: 0.5)
                    .padding(.bottom, 12)
            }
            .frame(height: 62)
            #else
            .frame(height: 96)
            #endif
            .ignoresSafeArea(.container, edges: .top)
    }
}

private struct MessageEntryRow: View, Equatable {
    let item: TimelineItem
    let fontScale: CGFloat

    static func == (lhs: MessageEntryRow, rhs: MessageEntryRow) -> Bool {
        lhs.item.id == rhs.item.id
            && lhs.item.role == rhs.item.role
            && lhs.item.text == rhs.item.text
            && Int((lhs.fontScale * 100).rounded()) == Int((rhs.fontScale * 100).rounded())
    }

    var body: some View {
        switch item.role {
        case .user:
            HStack {
                Spacer(minLength: 0)
                Text(item.text)
                    #if os(macOS)
                    .font(.system(size: 15 * fontScale))
                    .lineSpacing(3 * fontScale)
                    #else
                    .font(.body)
                    #endif
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: RelativityLayout.maxUserBubbleWidth, alignment: .leading)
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
            MarkdownContentView(text: item.text, fontScale: fontScale)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)

        case .system:
            Text(item.text)
                #if os(macOS)
                .font(.system(size: 12 * fontScale))
                #else
                .font(.caption)
                #endif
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
    @Environment(\.relativityFontScale) private var fontScale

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
                            .font(.system(size: 13 * fontScale, weight: isLiveWorking || isWaitingApproval ? .medium : .regular))
                            #else
                            .font(.subheadline.weight(isLiveWorking || isWaitingApproval ? .medium : .regular))
                            #endif
                            .foregroundStyle(isWaitingApproval ? AnyShapeStyle(.orange) : (isLiveWorking ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)))
                            .lineLimit(1)

                        if let subtitle = activeSubtitleText {
                            Text(subtitle)
                                #if os(macOS)
                                .font(.system(size: 11 * fontScale))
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
    @Environment(\.relativityFontScale) private var fontScale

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
                                    .font(.system(size: 13 * fontScale, weight: .medium))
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
                            .font(.system(size: 12 * fontScale, design: .monospaced))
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
                    .font(.system(size: 13 * fontScale))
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
                    .font(.system(size: 12 * fontScale, design: .monospaced))
                    .lineSpacing(2)
                    #else
                    .font(.caption.monospaced())
                    #endif
                    .textSelection(.enabled)
            }
        }
    }
}

#endif

private struct AskQuestionCardView: View {
    @Environment(\.relativityFontScale) private var fontScale

    let prompt: AskQuestionPrompt
    let isHostOnline: Bool
    let onSubmit: (String) async throws -> Void

    @State private var currentIndex: Int = 0
    @State private var selectionsByQuestion: [Int: Set<Int>] = [:]
    @State private var skippedQuestions: Set<Int> = []
    @State private var isSubmitting: Bool = false
    @State private var submitError: String? = nil
    @State private var isResolvedExpanded: Bool = false

    private var safeIndex: Int {
        min(max(currentIndex, 0), max(prompt.questions.count - 1, 0))
    }

    private var currentQuestion: AskQuestionItem? {
        guard !prompt.questions.isEmpty else { return nil }
        return prompt.questions[safeIndex]
    }

    var body: some View {
        if prompt.isResolved {
            resolvedView
        } else if let q = currentQuestion {
            activeWizardView(q)
        }
    }

    private var resolvedView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    isResolvedExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isResolvedExpanded ? 90 : 0))
                        .frame(width: 12)

                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.green)

                    Text("Answered \(prompt.questions.count) \(prompt.questions.count == 1 ? "question" : "questions")")
                        #if os(macOS)
                        .font(.system(size: 13, weight: .medium))
                        #else
                        .font(.subheadline.weight(.medium))
                        #endif
                        .foregroundStyle(.secondary)

                    Spacer()
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isResolvedExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(prompt.questions) { q in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("\(q.index + 1). \(q.question)")
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text(q.isMultiSelect ? "Multiple choice" : "Single choice")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                            }
                            ForEach(q.options) { opt in
                                Text("[\(opt.index + 1)] \(opt.rawText)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 8)
                            }
                        }
                    }
                }
                .padding(.leading, 20)
                .padding(.bottom, 4)
            }
        }
    }

    private func activeWizardView(_ q: AskQuestionItem) -> some View {
        let selected = selectionsByQuestion[safeIndex] ?? []
        let canSubmitCurrent = !selected.isEmpty && !isSubmitting && isHostOnline
        let isLastQuestion = safeIndex + 1 >= prompt.questions.count

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("Question \(safeIndex + 1) of \(prompt.questions.count)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())

                Label(
                    q.isMultiSelect ? "Multi-select" : "Single choice",
                    systemImage: q.isMultiSelect ? "checklist" : "circle.inset.filled"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())

                Spacer()

                if prompt.questions.count > 1 {
                    HStack(spacing: 5) {
                        ForEach(0..<prompt.questions.count, id: \.self) { idx in
                            let isCurrent = idx == safeIndex
                            let hasAnswer = !(selectionsByQuestion[idx]?.isEmpty ?? true)
                            let isSkipped = skippedQuestions.contains(idx)
                            Capsule()
                                .fill(
                                    isCurrent
                                        ? Color.accentColor
                                        : (hasAnswer
                                            ? Color.accentColor.opacity(0.50)
                                            : (isSkipped ? Color.orange.opacity(0.55) : Color.primary.opacity(0.18)))
                                )
                                .frame(width: isCurrent ? 18 : 6, height: 6)
                                .animation(.easeInOut(duration: 0.18), value: safeIndex)
                                .onTapGesture {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        currentIndex = idx
                                    }
                                }
                        }
                    }
                }
            }

            Text(q.question)
                #if os(macOS)
                .font(.system(size: 15 * fontScale, weight: .semibold))
                .lineSpacing(3 * fontScale)
                #else
                .font(.headline)
                #endif
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                ForEach(q.options) { opt in
                    let isSelected = selected.contains(opt.index)
                    Button {
                        toggleOption(opt.index, for: q)
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(
                                systemName: q.isMultiSelect
                                    ? (isSelected ? "checkmark.square.fill" : "square")
                                    : (isSelected ? "largecircle.fill.circle" : "circle")
                            )
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.75))
                            .padding(.top, 1)

                            Text("\(opt.index + 1)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                .frame(width: 20, height: 20)
                                .background(
                                    (isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07)),
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )

                            VStack(alignment: .leading, spacing: 4) {
                                Text(opt.displayText)
                                    #if os(macOS)
                                    .font(.system(size: 13.5 * fontScale))
                                    .lineSpacing(2 * fontScale)
                                    #else
                                    .font(.subheadline)
                                    #endif
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)

                                if opt.isRecommended {
                                    Text("Recommended")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        #if os(iOS)
                        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                        #else
                        .frame(maxWidth: .infinity, alignment: .leading)
                        #endif
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.10),
                                    lineWidth: isSelected ? 1.25 : 0.75
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                }
            }

            if let submitError {
                Text(submitError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                if safeIndex > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            currentIndex = safeIndex - 1
                        }
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                            #if os(macOS)
                            .font(.system(size: 12.5, weight: .medium))
                            #else
                            .font(.subheadline.weight(.medium))
                            #endif
                    }
                    .relativityGlassButton(prominent: false)
                    .disabled(isSubmitting)
                }

                Spacer()

                Button {
                    skipQuestion(at: safeIndex)
                } label: {
                    Text("Skip")
                        #if os(macOS)
                        .font(.system(size: 12.5, weight: .medium))
                        #else
                        .font(.subheadline.weight(.medium))
                        #endif
                        .padding(.horizontal, 4)
                }
                .relativityGlassButton(prominent: false)
                .disabled(isSubmitting || (isLastQuestion && !isHostOnline))

                Button {
                    advanceOrSubmit(from: safeIndex)
                } label: {
                    HStack(spacing: 6) {
                        if isSubmitting && isLastQuestion {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isLastQuestion ? "Submit All" : "Next")
                            #if os(macOS)
                            .font(.system(size: 12.5, weight: .semibold))
                            #else
                            .font(.subheadline.weight(.semibold))
                            #endif
                    }
                    .padding(.horizontal, 6)
                }
                .relativityGlassButton(prominent: true)
                .disabled(!canSubmitCurrent)
            }
        }
        .padding(16)
        .relativityGlassCard(cornerRadius: 16)
        .shadow(color: .black.opacity(0.08), radius: 10, x: 0, y: 3)
    }

    private func toggleOption(_ optionIndex: Int, for q: AskQuestionItem) {
        submitError = nil
        skippedQuestions.remove(q.index)
        if q.isMultiSelect {
            var current = selectionsByQuestion[q.index] ?? []
            if current.contains(optionIndex) {
                current.remove(optionIndex)
            } else {
                current.insert(optionIndex)
            }
            selectionsByQuestion[q.index] = current
        } else {
            selectionsByQuestion[q.index] = [optionIndex]
        }
    }

    private func skipQuestion(at idx: Int) {
        submitError = nil
        selectionsByQuestion[idx] = []
        skippedQuestions.insert(idx)
        advanceOrSubmit(from: idx)
    }

    private func advanceOrSubmit(from idx: Int) {
        if idx + 1 < prompt.questions.count {
            withAnimation(.easeInOut(duration: 0.18)) {
                currentIndex = idx + 1
            }
            return
        }

        var answerMap: [Int: AskQuestionAnswerFormatter.Answer] = [:]
        for q in prompt.questions {
            let chosen = Array(selectionsByQuestion[q.index] ?? []).sorted()
            let skipped = skippedQuestions.contains(q.index) || chosen.isEmpty
            answerMap[q.index] = AskQuestionAnswerFormatter.Answer(
                selectedIndices: skipped ? [] : chosen,
                skipped: skipped
            )
        }
        let formatted = AskQuestionAnswerFormatter.format(prompt: prompt, answers: answerMap)
        submitError = nil
        isSubmitting = true
        Task {
            do {
                try await onSubmit(formatted)
                await MainActor.run {
                    isSubmitting = false
                }
            } catch {
                await MainActor.run {
                    submitError = error.localizedDescription
                    isSubmitting = false
                }
            }
        }
    }
}
