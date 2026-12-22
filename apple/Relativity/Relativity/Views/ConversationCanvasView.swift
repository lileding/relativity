import PDFKit
import RelativityCore
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ConversationCanvasView: View {
    let manager: MultiHostManager
    let scopedId: ScopedSessionID
    var onSelectSession: (ScopedSessionID) -> Void = { _ in }
    var onToggleDiff: (() -> Void)? = nil
    var onRenameSession: (() -> Void)? = nil
    var onDeleteSession: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var showingCodexTools = false
    #if os(macOS)
    @Environment(\.relativityFontScale) private var fontScale
    @State private var draft = ComposerDraft()
    @AppStorage(RelativityFontScale.storageKey) private var storedFontScale: Double = RelativityFontScale.defaultScale
    #else
    @State private var showingInfo = false
    @State private var inspectedApproval: ScopedApproval?
    @Environment(MobileDrafts.self) private var drafts
    private var draft: ComposerDraft { drafts[scopedId] }
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
    private var fontScale: CGFloat { bodySize / 15 }
    #endif

    @State private var composerHeight: CGFloat = 0
    @State private var noticeHeight: CGFloat = 0
    @State private var actionError: String?
    @State private var forking = false
    @State private var jump = 0
    @State private var unread = false
    @State private var file: ReadFileResponse?
    @State private var attachmentPreview: TranscriptFile?
    @State private var loadingAttachment = false
    @State private var isPinnedToBottom = true

    private var summary: SessionSummary? {
        manager.sessionSummary(for: scopedId)
    }

    private var items: [TimelineItem] {
        manager.timelines[scopedId] ?? []
    }

    private var projectedEntries: [ConversationTimelineEntry] {
        let drafts = manager.questionDrafts[scopedId] ?? []
        var entries = ConversationTimeline.project(items)
        entries.removeAll { entry in
            guard case .questionPrompt(let prompt) = entry else { return false }
            // A batch reply already includes each question next to its answer.
            if prompt.isResolved { return prompt.isCodex && prompt.questions.count > 1 }
            return drafts.contains { $0.prompt.id == prompt.id }
        }
        return entries
    }

    private var pendingQuestion: QuestionDraft? {
        guard let drafts = manager.questionDrafts[scopedId] else { return nil }
        return drafts.first { $0.isPresented && !$0.submitted } ?? drafts.first { !$0.submitted }
    }

    private var presentedQuestion: Binding<QuestionDraft?> {
        let draft = pendingQuestion
        let visible = draft?.isPresented == true ? draft : nil
        return Binding(get: { visible }, set: { if $0 == nil { draft?.isPresented = false } })
    }

    private var host: HostProfile? {
        manager.host(for: scopedId.hostId)
    }

    private var isHostOnline: Bool {
        manager.hostStates[scopedId.hostId]?.isConnected == true
    }

    #if os(iOS)
    private var projectName: String? {
        guard let summary else { return nil }
        if let name = summary.projectName { return name }
        guard let workspaceId = summary.workspaceId else { return nil }
        return manager.workspaces.first { $0.id == workspaceId && $0.hostId == scopedId.hostId }?.displayName
    }
    #endif

    private var conversationSubtitle: String {
        let hostName = host?.displayName ?? scopedId.hostId
        guard let summary else { return hostName }
        #if os(iOS)
        if let project = projectName {
            return "\(hostName) · \(project)"
        }
        #endif
        if summary.sessionKind == .workspace {
            let suffix = URL(fileURLWithPath: summary.cwd).lastPathComponent
            if !suffix.isEmpty {
                return "\(hostName) - \(suffix)"
            }
        }
        return hostName
    }

    private func attachment(_ id: String, _ path: String) async throws -> Data {
        guard let connection = manager.connection(for: scopedId.hostId) else {
            throw HostConnectionError.notConnected
        }
        return try await connection.attachment(sessionID: scopedId.sessionId, id: id, path: path)
    }

    private func handleAction(_ action: TranscriptWebView.Action) {
        switch action {
        case .pinned(let pinned):
            isPinnedToBottom = pinned
            if pinned {
                unread = false
                manager.readingPositions[scopedId] = nil
            }
        case .position(let id, let y):
            manager.readingPositions[scopedId] = (id, y)
        case .older, .newer, .detail:
            actionError = nil
            Task {
                do {
                    switch action {
                    case .older: try await manager.loadOlder(scopedId)
                    case .newer: try await manager.loadNewer(scopedId)
                    case .detail(let id): try await manager.expandMessage(id, in: scopedId)
                    default: break
                    }
                } catch { actionError = error.localizedDescription }
            }
        case .copy(let text): PlatformClipboard.copy(text)
        case .link(let url):
            #if os(macOS)
            if !NSWorkspace.shared.open(url) { actionError = "Could not open link." }
            #else
            openURL(url) { accepted in
                if !accepted { actionError = "Could not open link." }
            }
            #endif
        case .diff: onToggleDiff?()
        case .error(let message): actionError = message
        case .preview(let id, let path, let line):
            guard !loadingAttachment else { return }
            actionError = nil
            loadingAttachment = true
            Task {
                defer { loadingAttachment = false }
                do {
                    let data = try await attachment(id, path)
                    attachmentPreview = try await TranscriptFile(path: path, data: data, line: line)
                } catch { actionError = error.localizedDescription }
            }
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

    private func messages(topInset: CGFloat = 0, bottomInset: CGFloat = 0) -> some View {
        TranscriptWebView(
            entries: projectedEntries, scale: fontScale, online: isHostOnline,
            state: summary?.runState ?? .idle, jump: jump,
            hasOlder: manager.hasOlder(scopedId), hasNewer: manager.hasNewer(scopedId),
            topInset: topInset, bottomInset: bottomInset,
            initialPosition: manager.readingPositions[scopedId], attachment: attachment, onAction: handleAction
        )
        .id(scopedId)
        .onChange(of: manager.cachedSeq(for: scopedId)) { old, new in
            if !isPinnedToBottom && new > old { unread = true }
        }
    }

    @ViewBuilder
    private var conversation: some View {
        GeometryReader { bounds in
            let top = bounds.safeAreaInsets.top + noticeHeight
            GeometryReader { page in
                // The keyboard already shortens the page. Only reserve the exposed home indicator area.
                let extensionHeight = page.size.height - bounds.size.height - bounds.safeAreaInsets.top
                let bottom = composerHeight + max(0, extensionHeight)
                messages(topInset: top, bottomInset: bottom)
                    .overlay(alignment: .top) {
                        LinearGradient(
                            colors: [canvasBackgroundColor.opacity(0.94), canvasBackgroundColor.opacity(0)],
                            startPoint: .top, endPoint: .bottom
                        )
                        #if os(iOS)
                        .frame(height: top)
                        #else
                        .frame(height: top + 24)
                        #endif
                        .allowsHitTesting(false)
                    }
                    .overlay(alignment: .bottom) {
                        LinearGradient(
                            stops: [
                                .init(color: canvasBackgroundColor.opacity(0), location: 0),
                                .init(color: canvasBackgroundColor.opacity(0.28), location: 0.51),
                                .init(color: canvasBackgroundColor, location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                        #if os(iOS)
                        .frame(height: bottom * 0.75)
                        #else
                        .frame(height: bottom)
                        #endif
                        .allowsHitTesting(false)
                    }
            }
            .ignoresSafeArea(.container, edges: .vertical)
        }
        .overlay(alignment: .top) {
            VStack(spacing: 0) { offlineNotice }
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    noticeHeight = $0
                }
        }
        .overlay(alignment: .bottom) {
            composerContent()
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    composerHeight = $0
                }
        }
        #if os(iOS)
        .overlay(alignment: .bottom) {
            if !isPinnedToBottom && !items.isEmpty {
                jumpButton.padding(.bottom, composerHeight + 2)
            }
        }
        #endif
    }

    private var transcript: some View {
        Group {
            conversation
        }
        .overlay { if loadingAttachment { ProgressView().padding().background(.regularMaterial, in: Circle()) } }
        .sheet(item: $attachmentPreview) { document in
            let panel = AttachmentPreview(document: document) { attachmentPreview = nil }
            #if os(iOS)
            if #available(iOS 18, *) {
                panel.presentationSizing(.page)
            } else {
                panel
            }
            #else
            panel
            #endif
        }
        .sheet(isPresented: $showingCodexTools) {
            CodexTools(
                manager: manager, session: scopedId, state: summary?.runState ?? .idle,
                lastTurn: items.last(where: { $0.turnId?.isEmpty == false })?.turnId,
                select: onSelectSession
            )
        }
        .sheet(item: presentedQuestion) { draft in
            QuestionSheet(draft: draft, isHostOnline: isHostOnline) { answer in
                guard pendingQuestion === draft else { throw QuestionError.alreadyAnswered }
                try await manager.sendPrompt(to: scopedId, text: answer)
                draft.submitted = true
            }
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
                }
                .padding()
                #if os(macOS)
                .frame(minWidth: 620, minHeight: 460)
                #else
                .presentationDragIndicator(.visible)
                #endif
            }
        }
    }

    private enum QuestionError: LocalizedError {
        case alreadyAnswered
        var errorDescription: String? { "This question is no longer active." }
    }

    private var canvasBackgroundColor: Color {
        colorScheme == .dark ? Color(red: 21 / 255, green: 22 / 255, blue: 25 / 255) : .white
    }

    @ViewBuilder
    private var offlineNotice: some View {
        if !isHostOnline || manager.historyErrors[scopedId] != nil {
            HStack(spacing: 8) {
                if !isHostOnline {
                    Image(systemName: "wifi.slash")
                    Text("\(host?.displayName ?? "Host") is offline — showing cached transcript")
                } else if let error = manager.historyErrors[scopedId] {
                    Image(systemName: "exclamationmark.triangle")
                    Text(
                        items.isEmpty
                            ? "Could not load conversation. \(error)" : "Transcript may be out of date. \(error)")
                    Button("Retry") {
                        Task { await manager.openSession(scopedId) }
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.orange)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .relativityGlassCard(cornerRadius: 16, tint: .orange.opacity(0.18))
            .padding(.top, 8)
            .padding(.horizontal, RelativityLayout.transcriptHorizontalPadding)
        }
    }

    private var jumpButton: some View {
        Button {
            manager.showLatest(scopedId)
            manager.readingPositions[scopedId] = nil
            unread = false
            isPinnedToBottom = true
            jump += 1
        } label: {
            Image(systemName: "arrow.down")
                .font(.system(size: 15, weight: .semibold))
                #if os(macOS)
            .frame(width: 36, height: 36)
                #else
            .frame(width: 44, height: 44)
                #endif
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .relativityGlassCapsule(interactive: true)
        .overlay(alignment: .topTrailing) {
            if unread { Circle().fill(Color.accentColor).frame(width: 9, height: 9) }
        }
        .accessibilityLabel(unread ? "New messages" : "Jump to latest")
        .help("Jump to latest")
        .transition(.opacity)
    }

    private func composerContent() -> some View {
        VStack(spacing: 8) {
            #if os(iOS)
            if let approval = manager.pendingApprovals.first(where: {
                $0.hostId == scopedId.hostId && $0.sessionId == scopedId.sessionId
            }) {
                GlobalApprovalBanner(manager: manager, approval: approval) { inspectedApproval = approval }
                    .id(approval.id)
            }
            #endif
            if let actionError {
                Text(actionError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .relativityGlassCard(cornerRadius: 12, tint: .red.opacity(0.15))
            }

            if let question = pendingQuestion, !question.isPresented {
                Button {
                    question.isPresented = true
                } label: {
                    Label(QuestionSheet.chinese ? "继续回答" : "Resume answer", systemImage: "square.and.pencil")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .relativityGlassCard(cornerRadius: 22, interactive: true)
                }
                .buttonStyle(.plain)
            }

            if summary?.readOnly == true {
                HStack {
                    Label("Claude Code · Read only", systemImage: "eye")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    forkButton
                }
                .padding(12)
                .relativityGlassCard(cornerRadius: 22)
                .task(id: scopedId) { await manager.followExternalSession(scopedId) }
            } else {
                ComposerBarView(draft: draft, manager: manager, scopedId: scopedId, summary: summary)
            }
        }
        #if os(macOS)
        .overlay(alignment: .top) {
            if !isPinnedToBottom && !items.isEmpty {
                jumpButton.offset(y: -46)
            }
        }
        #endif
        .frame(maxWidth: RelativityLayout.transcriptMaxWidth)
        .padding(.horizontal, RelativityLayout.transcriptHorizontalPadding)
        .padding(.top, 6)
        .padding(.bottom, RelativityLayout.floatingComposerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder
    private var titledTranscript: some View {
        #if os(macOS)
        if #available(macOS 26, *) {
            transcript
                .toolbar(removing: .title)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 0) {
                            Text(summary?.title ?? "Conversation").font(.headline)
                            Text(conversationSubtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .glassEffect(.regular, in: Capsule())
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
        } else {
            transcript
        }
        #else
        transcript
        #endif
    }

    var body: some View {
        Group {
            titledTranscript
        }
        .background {
            canvasBackgroundColor
                .ignoresSafeArea()
                .relativityBackgroundExtension()
        }
        .relativityFloatingToolbar()
        .navigationTitle(summary?.title ?? "Conversation")
        #if os(macOS)
        .relativityNavigationSubtitle(conversationSubtitle)
        #else
        .sheet(item: $inspectedApproval) { approval in
            ApprovalDetailSheet(manager: manager, approval: approval)
        }
        .sheet(isPresented: $showingInfo) {
            NavigationStack {
                List {
                    Text(summary?.title ?? "Conversation").font(.headline).textSelection(.enabled)
                    LabeledContent("Host", value: host?.displayName ?? scopedId.hostId)
                    if let summary {
                        let harness = manager.hostInfos[scopedId.hostId]?.harnesses.first { $0.id == summary.harnessId }
                        LabeledContent("Harness", value: harness?.name ?? summary.harnessId)
                        if summary.sessionKind == .workspace {
                            if let projectName { LabeledContent("Project", value: projectName) }
                            LabeledContent("Directory", value: summary.cwd).textSelection(.enabled)
                            if let branch = summary.worktreeBranch { LabeledContent("Branch", value: branch) }
                        }
                    }
                }
                .navigationTitle("Conversation")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { showingInfo = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .principal) {
                Button {
                    showingInfo = true
                } label: {
                    VStack(spacing: 1) {
                        Text(summary?.title ?? "Conversation").font(.subheadline.bold())
                        Text(conversationSubtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .relativityGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Conversation details")
            }
            if #available(iOS 27.0, *) {
                if let summary, summary.sessionKind == .workspace, let onToggleDiff {
                    ToolbarItem(placement: .topBarPinnedTrailing) {
                        Button(action: onToggleDiff) {
                            Label("Diff", systemImage: "sidebar.right")
                        }
                        .keyboardShortcut("d", modifiers: .command)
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
                    .padding(.leading, 8)
            }
            #endif
            if let summary, summary.sessionKind == .workspace, let onToggleDiff {
                Button(action: onToggleDiff) {
                    Label("Diff", systemImage: "sidebar.right")
                }
                #if os(iOS)
                .keyboardShortcut("d", modifiers: .command)
                #endif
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

    private var forkButton: some View {
        Button {
            forking = true
            actionError = nil
            Task {
                defer { forking = false }
                do {
                    let branch = try await manager.forkSession(scopedId)
                    if manager.activeSessionId == scopedId { onSelectSession(branch) }
                } catch { actionError = error.localizedDescription }
            }
        } label: {
            Label(forking ? "Forking…" : "Fork", systemImage: "arrow.triangle.branch")
        }
        .disabled(!isHostOnline || forking || summary?.runState == .running || summary?.runState == .waitingApproval)
    }

    @ViewBuilder
    private var sessionOverflowMenuContents: some View {
        if summary?.harnessId == "claude" { forkButton }
        if summary?.harnessId == "codex" {
            Button { showingCodexTools = true } label: {
                Label("Codex", systemImage: "slider.horizontal.3")
            }
            .disabled(!isHostOnline)
        }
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

}

private struct QuestionSheet: View {
    @Bindable var draft: QuestionDraft
    let isHostOnline: Bool
    let onSubmit: (String) async throws -> Void

    @Environment(\.colorScheme) private var scheme
    @FocusState private var editing: Bool
    @State private var sending = false
    @State private var failure: String?
    @State private var contentHeight: CGFloat = 320
    @State private var footerHeight: CGFloat = 72

    static var chinese: Bool { Locale.preferredLanguages.first?.hasPrefix("zh") == true }
    private var chinese: Bool { Self.chinese }
    private var question: AskQuestionItem { draft.current }
    private var accent: Color {
        scheme == .dark ? Color(red: 1, green: 0.69, blue: 0.22) : Color(red: 1, green: 0.62, blue: 0.06)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 14) {
                        header
                        VStack(spacing: 0) {
                            ForEach(question.options) { option in
                                choice(option)
                                Divider().padding(.leading, 50).padding(.trailing, 14)
                            }
                            editor.id(question.id)
                        }
                        .background(scheme == .dark ? Color.white.opacity(0.075) : Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .padding(.top, 20)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                    .id("title")
                    .onGeometryChange(for: CGFloat.self) {
                        ceil($0.size.height)
                    } action: {
                        contentHeight = $0
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: editing) { _, focused in
                    if focused {
                        draft.beginEditing()
                        reader.scrollTo(question.id, anchor: .bottom)
                    }
                }
                .onChange(of: draft.page) { _, _ in reader.scrollTo("title", anchor: .top) }
            }
            footer.onGeometryChange(for: CGFloat.self) {
                ceil($0.size.height)
            } action: {
                footerHeight = $0
            }
        }
        .tint(accent)
        .buttonStyle(.plain)
        .disabled(sending)
        .interactiveDismissDisabled(sending)
        #if os(macOS)
        .frame(width: 500, height: min(620, contentHeight + footerHeight))
        .background(Color(nsColor: .windowBackgroundColor))
        #else
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .presentationDetents([.height(contentHeight + footerHeight), .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                if draft.prompt.questions.count > 1 {
                    HStack(spacing: 10) {
                        Text("\(draft.page + 1) / \(draft.prompt.questions.count)").monospacedDigit()
                        if question.isMultiSelect { Text(chinese ? "可多选" : "Select all that apply") }
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                }
                Text(verbatim: question.question)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if question.isMultiSelect && draft.prompt.questions.count == 1 {
                    Text(chinese ? "可多选" : "Select all that apply")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                draft.isPresented = false
            } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary).frame(width: 30, height: 30)
                    .background(.quaternary, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .padding(.top, -7).padding(.trailing, -7)
            .accessibilityLabel(chinese ? "关闭" : "Close")
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 4)
    }

    private func choice(_ option: AskQuestionOption) -> some View {
        let selected = draft.selected.contains(option.index)
        let mark = RoundedRectangle(cornerRadius: question.isMultiSelect ? 6 : 11, style: .continuous)
        return Button {
            editing = false
            draft.toggle(option.index)
        } label: {
            HStack(spacing: 13) {
                mark.fill(selected ? accent : Color.clear)
                    .overlay { if !selected { mark.strokeBorder(.secondary.opacity(0.7), lineWidth: 1.5) } }
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(
                                .black)
                        }
                    }
                    .frame(width: 21, height: 21)
                Text(verbatim: option.displayText)
                    .fontWeight(selected ? .semibold : .regular)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if option.isRecommended {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(accent)
                        .accessibilityLabel(chinese ? "推荐" : "Recommended")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(selected && !question.isMultiSelect ? accent.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var placeholder: String {
        if question.options.isEmpty { return chinese ? "输入答案…" : "Your answer…" }
        if question.isMultiSelect { return chinese ? "补充其他答案…" : "Add another answer…" }
        return chinese ? "输入其他答案…" : "Other answer…"
    }

    private var editor: some View {
        let active = editing || !draft.text.isEmpty
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return HStack(alignment: .top, spacing: 13) {
            Image(systemName: "square.and.pencil")
                .frame(width: 21, height: 24)
                .foregroundStyle(active ? accent : .secondary)
            TextField(placeholder, text: $draft.text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($editing)
                .frame(minHeight: 24)
                .accessibilityLabel(placeholder)
            if !draft.text.isEmpty {
                Button {
                    draft.text = ""
                    editing = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .padding(-10)
                .accessibilityLabel(chinese ? "清空" : "Clear")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(active ? accent.opacity(0.1) : Color.clear, in: shape)
        .overlay { if editing { shape.strokeBorder(accent.opacity(0.75), lineWidth: 1.2) } }
        .contentShape(Rectangle())
        .onTapGesture { editing = true }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
            HStack(spacing: 12) {
                if draft.page > 0 {
                    Button {
                        editing = false
                        failure = nil
                        draft.previous()
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(chinese ? "上一题" : "Previous question")
                }
                Button {
                    draft.skip()
                    advance()
                } label: {
                    Text(chinese ? "跳过" : "Skip")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 54, minHeight: 44).contentShape(Rectangle())
                }
                .disabled(draft.isLast && !isHostOnline)
                Spacer()
                let enabled = draft.canAdvance && (!draft.isLast || isHostOnline)
                Button(action: advance) {
                    Group {
                        if sending {
                            ProgressView().controlSize(.small)
                        } else if draft.isLast {
                            Text(chinese ? "提交" : "Submit")
                        } else {
                            Text(chinese ? "下一题" : "Next")
                        }
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(enabled ? Color.black : Color.secondary)
                    .padding(.horizontal, 20)
                    .frame(minWidth: 108, minHeight: 44)
                    .background(enabled ? accent : Color.secondary.opacity(0.12), in: Capsule())
                }
                .disabled(!enabled)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 16)
    }

    private func advance() {
        editing = false
        failure = nil
        guard draft.isLast else {
            draft.next()
            return
        }
        guard !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                try await onSubmit(draft.reply())
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct AttachmentDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.init(data: bytes)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

#if os(macOS)
private struct AttachmentSheetWindow: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let window, self?.window === window, window.sheetParent != nil else { return }
                window.styleMask.insert(.resizable)
                window.minSize = NSSize(width: 620, height: 420)
                let visible = window.screen?.visibleFrame.size ?? window.frame.size
                window.setContentSize(NSSize(width: min(960, visible.width), height: min(700, visible.height)))
                window.makeFirstResponder(nil)
            }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}
#endif

private struct AttachmentPreview: View {
    let document: TranscriptFile
    let close: () -> Void
    @State private var zoom = false
    @State private var saving = false
    @State private var saveError: String?
    @State private var previewFailed = false
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var sourceSize: CGFloat = 16
    #else
    @Environment(\.relativityFontScale) private var fontScale
    private var sourceSize: CGFloat { 15 * fontScale }
    #endif

    @State private var showingSource = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    #endif

    private var canSwitch: Bool {
        switch document.content {
        case .markdown, .html: return true
        default: return false
        }
    }

    private var content: TranscriptFile.Content {
        if showingSource {
            switch document.content {
            case .markdown(let text): return .source(text)
            case .html: return .source(String(decoding: document.data, as: UTF8.self))
            default: break
            }
        }
        return document.content
    }

    private var modePicker: some View {
        Picker("Display", selection: $showingSource) {
            Text("预览").tag(false)
            Text("源码").tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(width: 144)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 19, weight: .medium))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var actions: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                if case .image = document.content {
                    Button {
                        zoom.toggle()
                    } label: {
                        icon(zoom ? "minus.magnifyingglass" : "plus.magnifyingglass")
                    }
                    .accessibilityLabel(zoom ? "Fit" : "Actual Size")
                    .help(zoom ? "Fit" : "Actual Size")
                }
                ShareLink(item: document.url, preview: SharePreview(document.name)) {
                    icon("square.and.arrow.up")
                }
                .accessibilityLabel("Share")
                .help("Share")
                Button {
                    saving = true
                } label: {
                    icon("square.and.arrow.down")
                }
                .accessibilityLabel("Download")
                .help("Download")
            }
            .padding(.horizontal, 4)
            .relativityGlassCapsule()
            Button(action: close) { icon("xmark") }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                .help("Close")
                .relativityGlassCapsule()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Text(verbatim: document.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            #if os(macOS)
            if canSwitch { modePicker }
            #else
            if canSwitch && widthClass != .compact { modePicker }
            #endif
            actions.fixedSize()
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            header
            #if os(iOS)
            if canSwitch && widthClass == .compact { modePicker }
            #endif
            if let saveError { Text(saveError).foregroundStyle(.red) }
            preview
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding()
        .onChange(of: showingSource) { previewFailed = false }
        #if os(macOS)
        .frame(
            minWidth: 620, idealWidth: 960, maxWidth: .infinity,
            minHeight: 420, idealHeight: 700, maxHeight: .infinity
        )
        .background(AttachmentSheetWindow())
        #endif
        .fileExporter(
            isPresented: $saving, document: AttachmentDocument(data: document.data),
            contentType: .data,
            defaultFilename: document.name
        ) { result in
            if case .failure(let error) = result { saveError = error.localizedDescription }
        }
    }

    @ViewBuilder
    private var preview: some View {
        let display = content
        switch display {
        case .image(let image):
            let picture = Image(decorative: image, scale: 1)
            Group {
                if zoom {
                    ScrollView([.horizontal, .vertical]) { picture }
                } else {
                    picture.resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .onTapGesture(count: 2) { zoom.toggle() }
        case .html:
            HTMLAttachmentPreview(data: document.data)
        case .pdf(let pdf):
            PDFPreview(document: pdf)
        case .markdown where !previewFailed, .source where !previewFailed:
            TextAttachmentPreview(content: display, file: document, size: sourceSize, failed: $previewFailed)
                .id(sourceSize)
                .id(showingSource)
        default:
            ContentUnavailableView {
                Label(document.name, systemImage: "doc")
            } description: {
                Text(ByteCountFormatter.string(fromByteCount: Int64(document.data.count), countStyle: .file))
                Text("Preview unavailable")
            }
        }
    }
}

@MainActor
private struct PDFPreview {
    let document: PDFDocument

    func makeView() -> PDFView {
        let view = PDFView()
        view.document = document
        view.autoScales = true
        return view
    }
}

#if os(macOS)
extension PDFPreview: NSViewRepresentable {
    func makeNSView(context: Context) -> PDFView { makeView() }
    func updateNSView(_ view: PDFView, context: Context) {}
}
#else
extension PDFPreview: UIViewRepresentable {
    func makeUIView(context: Context) -> PDFView { makeView() }
    func updateUIView(_ view: PDFView, context: Context) {}
}
#endif

private struct CodexTools: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager
    let session: ScopedSessionID
    let state: SessionRunState
    let lastTurn: String?
    let select: (ScopedSessionID) -> Void
    @State private var section = "queue"
    @State private var rows: [CodexActionPage.Row] = []
    @State private var cursor: String?
    @State private var input = ""
    @State private var editingKey: String?
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmation: String?
    @State private var target: String?

    @State private var details: [CodexActionPage.Row] = []
    @State private var showingDetails = false
    @State private var localResults = false
    @State private var query = ""

    private var searching: Bool { ["search", "find", "fileSearch", "pluginSearch"].contains(section) }

    private let sections: [(String, [(String, String)])] = [
        (
            "Conversation",
            [
                ("queue", "Queue"), ("goal", "Goal"), ("find", "Find in conversation"),
                ("timeline", "Activity"), ("attachments", "Thread references"),
                ("memory", "Memory"), ("memoryStatus", "Memory status"), ("terminals", "Background terminals"),
            ]
        ),
        (
            "Workspace",
            [
                ("search", "Search conversations"), ("archived", "Archived"), ("projects", "Projects"),
                ("files", "Project files"), ("fileSearch", "Find project files"), ("sections", "Sections"),
            ]
        ),
        (
            "Models & settings",
            [
                ("models", "Models"), ("providers", "Providers"), ("providerCapabilities", "Provider capabilities"),
                ("modes", "Collaboration modes"), ("permissions", "Permission profiles"),
                ("configuration", "Configuration"), ("requirements", "Host policy"),
                ("features", "Experimental features"),
            ]
        ),
        (
            "Extensions",
            [
                ("skills", "Skills"), ("plugins", "Plugins"), ("catalog", "Plugin catalog"),
                ("pluginSearch", "Search plugins"), ("hooks", "Hooks"),
                ("apps", "Apps"), ("installedApps", "Installed apps"), ("mcp", "MCP servers"),
            ]
        ),
        (
            "Voice",
            [
                ("voiceSettings", "Account voice"), ("voices", "Voices"), ("realtimeHistory", "Voice history"),
            ]
        ),
        (
            "Host & account",
            [
                ("account", "Account"), ("gateway", "Gateway status"), ("limits", "Rate limits"),
                ("diagnostics", "Server diagnostics"), ("workspaceMessages", "Workspace messages"),
                ("securityNotice", "Security setup"), ("verificationStatus", "User verification"),
                ("usage", "Token usage"), ("remote", "Remote control"), ("remoteClients", "Connected clients"),
            ]
        ),
    ]

    private var placeholder: String {
        switch section {
        case "search": return "Search"
        case "find": return "Find in conversation"
        case "fileSearch": return "File name"
        case "pluginSearch": return "Plugin name"
        case "projects": return editingKey == nil ? "Project name for current directory" : "Project name"
        case "sections": return "Section name"
        case "goal": return "Goal"
        default: return "Message"
        }
    }

    private var confirmationTitle: String {
        switch confirmation {
        case "revert": return "Remove the last turn on the host? Files will stay unchanged."
        case "review": return "Start a Codex review of uncommitted changes in this conversation?"
        case "cleanTerminals": return "Stop all background terminals in this conversation?"
        case "deleteSection": return "Delete this section on the host?"
        case "reloadMcp": return "Reload MCP servers on this host?"
        case "createProject": return "Create a project using the current conversation’s directory?"
        case "defaultProvider": return "Change the default model provider on this host?"
        case "enableSkill": return "Enable this skill on the host?"
        case "disableSkill": return "Disable this skill on the host?"
        case "selectVoice": return "Use this voice for the account?"
        case "setTurnModel": return "Change the model for the active turn?"
        default: return "Apply this change on the host?"
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Codex", selection: $section) {
                        ForEach(sections, id: \.0) { group in
                            Section(group.0) {
                                ForEach(group.1, id: \.0) { pair in Text(pair.1).tag(pair.0) }
                            }
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(busy)
                    if let mutation = CodexActionPage.editAction(section: section, key: editingKey) {
                        HStack {
                            TextField(placeholder, text: $input, axis: .vertical)
                                .lineLimit(1...6)
                            let adding = editingKey == nil && section != "goal"
                            Button(searching ? "Search" : adding ? "Add" : "Save") {
                                if section == "sections" || section == "projects" {
                                    confirm(mutation, editingKey)
                                } else {
                                    run(mutation, key: editingKey)
                                }
                            }
                            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                        }
                        if editingKey != nil {
                            Button("Cancel edit") {
                                editingKey = nil
                                input = ""
                            }
                        }
                    }
                }
                Group {
                    switch section {
                    case "sections":
                        Button("Remove conversation from section") { confirm("leaveSection") }
                    case "memory":
                        Button("Enable memory") { confirm("enableMemory") }
                        Button("Disable memory") { confirm("disableMemory") }
                    case "mcp":
                        Button("Reload MCP servers") { confirm("reloadMcp") }
                    case "terminals" where !rows.isEmpty:
                        Button("Stop all terminals", role: .destructive) { confirm("cleanTerminals") }
                    default: EmptyView()
                    }
                }.disabled(busy)
                if localResults {
                    Text("This host does not support this query. Only loaded messages are included.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
                if busy { ProgressView() }
                if rows.isEmpty && !busy && problem == nil && (!searching || !query.isEmpty) {
                    Text("No entries").foregroundStyle(.secondary)
                }
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    VStack(alignment: .leading, spacing: 6) {
                        Text(row.title).font(.headline).textSelection(.enabled)
                        if !row.detail.isEmpty {
                            Text(row.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if section == "goal" {
                            HStack(spacing: 18) {
                                if row.key == "paused" {
                                    Button("Resume") { confirm("resumeGoal") }
                                } else if row.key == "active" {
                                    Button("Pause") { confirm("pauseGoal") }
                                }
                                Button("Clear goal") { confirm("clearGoal") }
                            }.buttonStyle(.borderless).disabled(busy)
                        } else if let key = row.key {
                            controls(key, row.title).buttonStyle(.borderless).disabled(busy)
                        }
                    }.padding(.vertical, 4)
                }
                if let cursor, !searching || query == input {
                    Button("Load more") { run(section, cursor: cursor) }.disabled(busy)
                }
                Section("Conversation") {
                    Button("Fork conversation") { run("fork") }
                    Button("Review uncommitted changes") { confirm("review") }.disabled(state != .idle)
                    Button("Compact context") { confirm("compact") }
                    Button("Archive on host") { confirm("archive") }
                    if let lastTurn {
                        Button("Remove last turn from history", role: .destructive) { confirm("revert", lastTurn) }
                    }
                }.disabled(busy)
            }
            .navigationDestination(isPresented: $showingDetails) {
                List {
                    if details.isEmpty { Text("No details available") }
                    ForEach(details.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(details[index].title).font(.headline)
                            if !details[index].detail.isEmpty {
                                Text(details[index].detail).foregroundStyle(.secondary)
                            }
                        }.textSelection(.enabled)
                    }
                }.navigationTitle("Details")
            }
            .navigationTitle("Codex")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { run(section) }
                        .disabled(busy || (searching && input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .onAppear { run(section) }
            .onChange(of: section) {
                input = ""
                editingKey = nil
                problem = nil
                rows = []
                cursor = nil
                localResults = false
                query = ""
                if !searching { run(section) }
            }
            .confirmationDialog(
                confirmationTitle,
                isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                titleVisibility: .visible
            ) {
                if let confirmation {
                    Button("Confirm", role: .destructive) { run(confirmation, key: target) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 500)
        #endif
    }

    @ViewBuilder
    private func controls(_ key: String, _ text: String) -> some View {
        switch section {
        case "queue":
            HStack(spacing: 18) {
                Button("Start") { run("startQueued", key: key) }
                if cursor == nil, rows.first?.key != key, rows.allSatisfy({ $0.key != nil }) {
                    Button("Move to top") { run("reorder", key: key) }
                }
                Button("Edit") {
                    input = text
                    editingKey = key
                }
                Button("Remove", role: .destructive) { confirm("removeQueued", key) }
            }
        case "projects", "sections":
            HStack(spacing: 18) {
                if section == "sections" {
                    Button("Move here") { confirm("moveToSection", key) }
                    Button("Delete", role: .destructive) { confirm("deleteSection", key) }
                } else {
                    Button("Details") { run("projectDetails", key: key) }
                }
                Button("Rename") {
                    editingKey = key
                    input = text
                }
            }
        case "apps", "installedApps":
            Button("Tools and details") { run("appDetails", key: key) }
        case "plugins", "catalog":
            Button("Details") { run(section == "plugins" ? "installedPluginDetails" : "pluginDetails", key: key) }
        case "skills":
            HStack(spacing: 18) {
                Button("Enable") { confirm("enableSkill", key) }
                Button("Disable") { confirm("disableSkill", key) }
            }
        case "voiceSettings":
            Button("Use voice") { confirm("selectVoice", key) }
        case "providers":
            Button("Set as default") { confirm("defaultProvider", key) }
        case "models":
            HStack(spacing: 18) {
                Button("Set for future turns") { confirm("setModel", key) }
                if state == .running { Button("Set for this turn") { confirm("setTurnModel", key) } }
            }
        case "terminals":
            Button("Terminate", role: .destructive) { confirm("stopTerminal", key) }
        case "search":
            Button("Open") { open(key) }
        case "archived":
            Button("Restore") { confirm("restore", key) }
        default: EmptyView()
        }
    }

    private func confirm(_ action: String, _ key: String? = nil) {
        target = key
        confirmation = action
    }

    private func open(_ id: String) {
        dismiss()
        select(ScopedSessionID(hostId: session.hostId, sessionId: id))
    }

    private func run(_ action: String, key: String? = nil, cursor: String? = nil) {
        guard !busy, let host = manager.connection(for: session.hostId) else {
            problem = "Host unavailable"
            return
        }
        busy = true
        problem = nil
        let text = input
        if searching && cursor == nil {
            localResults = false
            query = text
            rows = []
            self.cursor = nil
        }
        Task {
            defer { busy = false }
            do {
                if action == "fork" {
                    let response = try await host.call(
                        method: "session/fork", params: .object(["sessionId": .string(session.sessionId)])
                    )
                    guard let id = response["sessionId"]?.stringValue else {
                        throw CocoaError(.coderValueNotFound)
                    }
                    open(id)
                    return
                }
                if ["projectDetails", "appDetails", "pluginDetails", "installedPluginDetails"].contains(action) {
                    let page = try await host.codexAction(action, session: session.sessionId, key: key)
                    details = page.rows
                    showingDetails = true
                    return
                }
                if action != section {
                    var order: [String] = []
                    if action == "reorder", let key {
                        order = [key] + rows.compactMap(\.key).filter { $0 != key }
                    }
                    _ = try await host.codexAction(
                        action, session: session.sessionId, text: text, key: key, order: order
                    )
                    if action == "archive" || action == "setModel" {
                        dismiss()
                        return
                    }
                    if action == "revert" {
                        await manager.openSession(session)
                        dismiss()
                        return
                    }
                    if ["compact", "review", "setTurnModel"].contains(action) {
                        dismiss()
                        return
                    }
                    if input == text && action == CodexActionPage.editAction(section: section, key: editingKey) {
                        editingKey = nil
                        input = ""
                    }
                }
                let page = try await host.codexAction(section, session: session.sessionId, text: text, cursor: cursor)
                if cursor == nil { rows = [] }
                rows.append(contentsOf: page.rows)
                self.cursor = page.nextCursor
            } catch HostConnectionError.rpc(let error)
                where error.code == -32601 && ["find", "timeline"].contains(action) && cursor == nil
            {
                let items = manager.timelines[session] ?? []
                rows =
                    action == "find"
                    ? CodexActionPage.localMatches(text, in: items).rows
                    : CodexActionPage.localActivity(in: items).rows
                self.cursor = nil
                localResults = true
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
