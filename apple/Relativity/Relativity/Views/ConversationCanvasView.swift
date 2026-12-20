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
    var onToggleDiff: (() -> Void)? = nil
    var onRenameSession: (() -> Void)? = nil
    var onDeleteSession: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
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
    @ScaledMetric(relativeTo: .body) private var fontScale: CGFloat = 16.0 / 15.0
    #endif

    @State private var composerHeight: CGFloat = 0
    @State private var noticeHeight: CGFloat = 0
    @State private var actionError: String?
    @State private var jump = 0
    @State private var unread = false
    @State private var question: AskQuestionPrompt?
    @State private var file: ReadFileResponse?
    @State private var attachmentPreview: AttachmentDocument?
    @State private var download: AttachmentDocument?
    @State private var loadingAttachment = false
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
        case .question(let prompt): question = prompt
        case .error(let message): actionError = message
        case .preview(let id, let path), .download(let id, let path):
            guard !loadingAttachment else { return }
            actionError = nil
            loadingAttachment = true
            Task {
                defer { loadingAttachment = false }
                do {
                    let data = try await attachment(id, path)
                    let url = URL(fileURLWithPath: path)
                    let name = url.lastPathComponent
                    if case .preview = action {
                        if ["html", "htm"].contains(url.pathExtension.lowercased()) {
                            attachmentPreview = AttachmentDocument(name: name, data: data)
                        } else {
                            let image = try await TranscriptImage.decode(data, maxPixels: 4096)
                            attachmentPreview = AttachmentDocument(name: name, data: data, image: image)
                        }
                    } else {
                        download = AttachmentDocument(name: name, data: data)
                    }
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
                        .frame(height: top + 24)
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
                        .frame(height: bottom)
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
            AttachmentPreview(document: document) { attachmentPreview = nil }
        }
        .fileExporter(
            isPresented: Binding(get: { download != nil }, set: { if !$0 { download = nil } }),
            document: download, contentType: download?.type ?? .data, defaultFilename: download?.name
        ) { result in
            if case .failure(let error) = result { actionError = error.localizedDescription }
        }
        .sheet(item: $question) { prompt in
            VStack(alignment: .trailing) {
                Button("Close") { question = nil }.keyboardShortcut(.cancelAction)
                AskQuestionCardView(prompt: prompt, isHostOnline: isHostOnline) { answer in
                    guard projectedEntries.contains(.questionPrompt(prompt)), !prompt.isResolved else {
                        throw QuestionError.alreadyAnswered
                    }
                    try await manager.sendPrompt(to: scopedId, text: answer)
                    question = nil
                }
            }
            .padding()
            #if os(macOS)
            .frame(width: 560, height: 450)
            #else
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #endif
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

            ComposerBarView(draft: draft, manager: manager, scopedId: scopedId, summary: summary)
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

}

private struct AskQuestionCardView: View {
    @Environment(\.relativityFontScale) private var fontScale

    let prompt: AskQuestionPrompt
    let isHostOnline: Bool
    let onSubmit: (String) async throws -> Void

    @State private var currentIndex: Int = 0
    @State private var selectionsByQuestion: [Int: Set<Int>] = [:]
    @State private var customAnswers: [Int: String] = [:]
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
            ScrollView { resolvedView }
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

    private func questionOptions(_ q: AskQuestionItem) -> some View {
        let selected = selectionsByQuestion[q.index] ?? []
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("Question \(safeIndex + 1) of \(prompt.questions.count)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())

                Label(
                    q.options.isEmpty ? "Text" : (q.isMultiSelect ? "Multi-select" : "Single choice"),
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
                            let hasAnswer =
                                !(selectionsByQuestion[idx]?.isEmpty ?? true)
                                || !customAnswers[idx, default: ""].isEmpty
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
        }
    }

    private func activeWizardView(_ q: AskQuestionItem) -> some View {
        let selected = selectionsByQuestion[safeIndex] ?? []
        let custom = customAnswers[q.index, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        let canSubmitCurrent = (!selected.isEmpty || !custom.isEmpty) && !isSubmitting && isHostOnline
        let isLastQuestion = safeIndex + 1 >= prompt.questions.count

        return VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                questionOptions(q)
            }
            .id(q.id)

            if prompt.isCodex {
                TextField(
                    "Your answer",
                    text: Binding(
                        get: { customAnswers[q.index, default: ""] },
                        set: { text in
                            customAnswers[q.index] = text
                            selectionsByQuestion[q.index] = []
                            skippedQuestions.remove(q.index)
                        }), axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...6)
                .disabled(isSubmitting)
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
        customAnswers[q.index] = nil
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
        customAnswers[idx] = nil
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
            let skipped = skippedQuestions.contains(q.index) || (chosen.isEmpty && customAnswers[q.index] == nil)
            answerMap[q.index] = AskQuestionAnswerFormatter.Answer(
                selectedIndices: skipped ? [] : chosen,
                skipped: skipped
            )
        }
        submitError = nil
        isSubmitting = true
        Task {
            do {
                let formatted =
                    prompt.isCodex
                    ? try AskQuestionAnswerFormatter.codexReply(
                        prompt: prompt, answers: answerMap, custom: customAnswers)
                    : AskQuestionAnswerFormatter.format(prompt: prompt, answers: answerMap)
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

private struct AttachmentDocument: FileDocument, Identifiable {
    static var readableContentTypes: [UTType] { [.data] }
    let name: String
    let data: Data
    let image: CGImage?
    var id: String { name }
    var type: UTType { UTType(filenameExtension: (name as NSString).pathExtension) ?? .data }

    init(name: String, data: Data, image: CGImage? = nil) {
        self.name = name
        self.data = data
        self.image = image
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.init(name: configuration.file.filename ?? "Attachment", data: bytes)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct AttachmentPreview: View {
    let document: AttachmentDocument
    let close: () -> Void
    @State private var zoom = false
    @State private var saving = false
    @State private var saveError: String?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(document.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if document.image != nil {
                    Button {
                        zoom.toggle()
                    } label: {
                        Label(
                            zoom ? "Fit" : "Actual Size",
                            systemImage: zoom ? "minus.magnifyingglass" : "plus.magnifyingglass")
                    }
                }
                Button {
                    saving = true
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                Button(action: close) { Label("Close", systemImage: "xmark") }.keyboardShortcut(.cancelAction)
            }
            .labelStyle(.iconOnly)
            .controlSize(.large)
            if let saveError { Text(saveError).foregroundStyle(.red) }
            if let image = document.image {
                let picture = Image(decorative: image, scale: 1)
                Group {
                    if zoom {
                        ScrollView([.horizontal, .vertical]) { picture }
                    } else {
                        picture.resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .onTapGesture(count: 2) { zoom.toggle() }
            } else {
                HTMLAttachmentPreview(data: document.data)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 880, height: 630)
        #endif
        .fileExporter(
            isPresented: $saving, document: document, contentType: document.type, defaultFilename: document.name
        ) { result in
            if case .failure(let error) = result { saveError = error.localizedDescription }
        }
    }
}
