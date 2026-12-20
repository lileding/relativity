import RelativityCore
import SwiftUI

struct NewSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager
    let preselectedWorkspace: WorkspaceRecord?
    let initialKind: SessionKind
    let onCreated: (ScopedSessionID) -> Void

    @State private var sessionKind: SessionKind
    @State private var selectedHostId: String
    @State private var selectedWorkspaceId: String?
    @State private var executionMode: ExecutionMode = .local
    @State private var selectedRepoPath: String = ""
    @State private var selectedHarnessId: String = "agy"

    @State private var gitRepos: [BrowseDirectoryEntry] = []
    @State private var nonGitDirectoryCount = 0
    @State private var isProbingGit = false
    @State private var isCreating = false
    @State private var errorMessage: String?

    init(
        manager: MultiHostManager,
        preselectedWorkspace: WorkspaceRecord? = nil,
        initialKind: SessionKind = .workspace,
        preferredHostId: String? = nil,
        onCreated: @escaping (ScopedSessionID) -> Void
    ) {
        self.manager = manager
        self.preselectedWorkspace = preselectedWorkspace
        self.initialKind = preselectedWorkspace != nil ? .workspace : initialKind
        self.onCreated = onCreated

        _sessionKind = State(initialValue: preselectedWorkspace != nil ? .workspace : initialKind)
        let defaultHost = preselectedWorkspace?.hostId
            ?? preferredHostId
            ?? manager.resolvedDefaultChatHostId()
            ?? manager.hosts.first?.id
            ?? ""
        _selectedHostId = State(initialValue: defaultHost)
        _selectedWorkspaceId = State(initialValue: preselectedWorkspace?.id ?? manager.workspaces.first?.id)
        _executionMode = State(initialValue: preselectedWorkspace?.defaultExecutionMode ?? .local)
        _selectedHarnessId = State(initialValue: preselectedWorkspace?.defaultHarnessId ?? "agy")
    }

    private var activeWorkspace: WorkspaceRecord? {
        manager.workspaces.first(where: { $0.id == selectedWorkspaceId })
    }

    private var effectiveHostId: String {
        if sessionKind == .workspace, let ws = activeWorkspace {
            return ws.hostId
        }
        return selectedHostId
    }

    private var availableHarnesses: [HarnessSpec] {
        (manager.hostInfos[effectiveHostId]?.harnesses ?? []).filter(\.available)
    }

    var body: some View {
        #if os(macOS)
        macBody
            .task(id: "\(selectedWorkspaceId ?? ""):\(executionMode.rawValue)") {
                if executionMode == .worktree {
                    await probeWorkspaceRepos()
                }
            }
        #else
        iosBody
            .onChange(of: availableHarnesses.map(\.id), initial: true) { _, ids in
                if !ids.contains(selectedHarnessId), let first = ids.first { selectedHarnessId = first }
            }
            .task(id: "\(selectedWorkspaceId ?? ""):\(executionMode.rawValue)") {
                if executionMode == .worktree {
                    await probeWorkspaceRepos()
                }
            }
        #endif
    }

    // MARK: - macOS 27 Sheet Presentation

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sessionKind == .chat ? "New Global Chat" : (activeWorkspace.map { "New Conversation in \($0.displayName)" } ?? "New Conversation"))
                        .font(.system(size: 16, weight: .semibold))
                    if sessionKind == .workspace,
                       let ws = activeWorkspace,
                       let host = manager.host(for: ws.hostId) {
                        Text("Host: \(host.displayName)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .relativityGlassCapsule(interactive: true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                sessionFormBody
                    .padding(20)
            }

            Divider()

            HStack(spacing: 10) {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .relativityGlassButton(prominent: false)

                Button(sessionKind == .chat ? "Create" : "Start Conversation") {
                    createSession()
                }
                .relativityGlassButton(prominent: true)
                .disabled(isCreateDisabled)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .frame(height: 54)
            .background(Color.primary.opacity(0.03))
        }
        .frame(width: sessionKind == .chat ? 430 : 540)
        .frame(minHeight: sessionKind == .chat ? 250 : 390, maxHeight: 560)
        .relativitySheetSurface(focused: sessionKind != .chat)
    }
    #endif

    // MARK: - Mobile presentation

    #if !os(macOS)
    private var iosBody: some View {
        NavigationStack {
            ScrollView {
                sessionFormBody
                    .padding(16)
            }
            .scrollContentBackground(.hidden)
            .relativityAutomaticScrollEdges(.top)
            .navigationTitle(sessionKind == .chat ? "New Chat" : "New Conversation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: createSession) {
                    Text(sessionKind == .chat ? "Start Chat" : "Start Conversation")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(isCreateDisabled || !availableHarnesses.contains { $0.id == selectedHarnessId })
                .keyboardShortcut(.return, modifiers: .command)
                .padding(.horizontal)
            }
        }
        .tint(.blue)
        .presentationDetents(sessionKind == .chat ? [.height(460), .large] : [.large])
        .presentationDragIndicator(.visible)
    }
    #endif

    // MARK: - Shared Card Form Body

    private var sessionFormBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            if preselectedWorkspace == nil && initialKind != .chat {
                Picker("Kind", selection: $sessionKind) {
                    Text("Workspace").tag(SessionKind.workspace)
                    Text("Global Chat").tag(SessionKind.chat)
                }
                .pickerStyle(.segmented)
            }

            #if os(iOS)
            if sessionKind == .chat {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Host").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(manager.hosts) { host in
                        let state = manager.hostStates[host.id] ?? .disconnected
                        Button {
                            selectedHostId = host.id
                        } label: {
                            HStack {
                                Image(systemName: "server.rack").foregroundStyle(host.accentColor.swiftUIColor)
                                Text(host.displayName).foregroundStyle(Color.primary)
                                Spacer()
                                if !state.isConnected { Text(state.shortLabel).foregroundStyle(.secondary) }
                                if host.id == selectedHostId { Image(systemName: "checkmark") }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        Divider()
                    }
                }
            } else {
                workspaceSessionSection
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("Harness").font(.subheadline).foregroundStyle(.secondary)
                if availableHarnesses.isEmpty {
                    Text("No available harnesses on this host.").foregroundStyle(.secondary).padding(.vertical)
                }
                ForEach(availableHarnesses) { harness in
                    Button {
                        selectedHarnessId = harness.id
                    } label: {
                        HStack {
                            HarnessIcon(id: harness.id)
                                .frame(width: 22, height: 22)
                                .foregroundStyle(
                                    manager.host(for: effectiveHostId)?.accentColor.swiftUIColor ?? .secondary)
                            Text(harness.name).foregroundStyle(Color.primary)
                            Spacer()
                            if harness.id == selectedHarnessId { Image(systemName: "checkmark") }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    Divider()
                }
            }
            #else
            if sessionKind == .chat {
                hostSelectionSection
            } else {
                workspaceSessionSection
            }

            if availableHarnesses.count > 1 {
                harnessSelectionSection
            }
            #endif

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    #if os(macOS)
    private var hostSelectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose Host")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                ForEach(manager.hosts) { host in
                    let hostState = manager.hostStates[host.id] ?? .disconnected
                    let isSelected = selectedHostId == host.id
                    Button {
                        selectedHostId = host.id
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(hostState.statusColor)
                                .frame(width: 8, height: 8)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.displayName)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.primary)
                                Text("\(host.endpointURL) - \(hostState.shortLabel)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.09), lineWidth: isSelected ? 1.2 : 0.75)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    #endif

    @ViewBuilder
    private var workspaceSessionSection: some View {
        if manager.workspaces.isEmpty {
            Text("No workspaces configured yet. Add a workspace first or switch to Global Chat.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            if preselectedWorkspace == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Workspace")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker("Workspace", selection: $selectedWorkspaceId) {
                        ForEach(manager.workspaces) { ws in
                            Text(ws.displayName).tag(Optional(ws.id))
                        }
                    }
                    #if os(macOS)
                    .labelsHidden()
                    #endif
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Execution Isolation")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)

                Picker("Mode", selection: $executionMode) {
                    Text("Local (All Directories)").tag(ExecutionMode.local)
                    Text("Isolate in Git Worktree").tag(ExecutionMode.worktree)
                }
                .pickerStyle(.segmented)
            }

            if executionMode == .local, let ws = activeWorkspace {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Accessible Directories (\(ws.directories.count))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    VStack(spacing: 6) {
                        ForEach(Array(ws.directories.enumerated()), id: \.element.id) { idx, dir in
                            HStack(spacing: 8) {
                                Image(systemName: idx == 0 ? "star.fill" : "folder.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(idx == 0 ? Color.accentColor : Color.secondary)
                                Text(dir.normalizedPath)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                if idx == 0 {
                                    Text("Primary")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
            } else if executionMode == .worktree {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Target Repository (cwd)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    if isProbingGit {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Probing Git repositories...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if gitRepos.isEmpty {
                        Text("No Git repositories detected in this workspace.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(gitRepos) { repo in
                                let isSelected = selectedRepoPath == repo.path
                                Button {
                                    selectedRepoPath = repo.path
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "arrow.triangle.branch")
                                            .font(.system(size: 13))
                                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(repo.name)
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(.primary)
                                            Text(repo.path)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer()
                                        Text(repo.currentBranch ?? "HEAD")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.primary.opacity(0.06), in: Capsule())
                                    }
                                    .padding(.horizontal, 12)
                                    #if os(iOS)
                                    .padding(.vertical, 10)
                                    .frame(minHeight: 48)
                                    #else
                                    .padding(.vertical, 9)
                                    #endif
                                    .background(
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .strokeBorder(isSelected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.09), lineWidth: isSelected ? 1.2 : 0.75)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if nonGitDirectoryCount > 0 {
                            Text("\(nonGitDirectoryCount) non-Git \(nonGitDirectoryCount == 1 ? "directory" : "directories") excluded from Worktree mode.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    #if os(macOS)
    private var harnessSelectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Agent Harness")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
                ForEach(availableHarnesses) { h in
                    let isSelected = selectedHarnessId == h.id
                    Button {
                        selectedHarnessId = h.id
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.name)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(h.id)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.09), lineWidth: isSelected ? 1.2 : 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    #endif

    private var isCreateDisabled: Bool {
        if isCreating { return true }
        if manager.hostStates[effectiveHostId]?.isConnected != true { return true }
        if sessionKind == .workspace {
            guard activeWorkspace != nil else { return true }
            if executionMode == .worktree && selectedRepoPath.isEmpty { return true }
        }
        return false
    }

    private func probeWorkspaceRepos() async {
        guard let ws = activeWorkspace,
              let conn = manager.connection(for: ws.hostId) else {
            gitRepos = []
            nonGitDirectoryCount = 0
            return
        }
        isProbingGit = true
        var rawFound: [(label: String, path: String, branch: String?)] = []
        var excluded = 0
        for dir in ws.directories {
            if let resp = try? await conn.browseDirectory(path: dir.normalizedPath), resp.isGitRepo {
                rawFound.append((
                    label: dir.displayLabel,
                    path: resp.currentPath,
                    branch: resp.currentBranch
                ))
            } else {
                excluded += 1
            }
        }
        let labelCounts = Dictionary(grouping: rawFound, by: \.label).mapValues(\.count)
        let found = rawFound.map { item -> BrowseDirectoryEntry in
            let displayName: String
            if (labelCounts[item.label] ?? 0) > 1 {
                let parent = URL(fileURLWithPath: item.path).deletingLastPathComponent().lastPathComponent
                displayName = (!parent.isEmpty && parent != "/") ? "\(parent)/\(item.label)" : item.path
            } else {
                displayName = item.label
            }
            return BrowseDirectoryEntry(
                name: displayName,
                path: item.path,
                isGitRepo: true,
                currentBranch: item.branch
            )
        }
        gitRepos = found
        nonGitDirectoryCount = excluded
        if !found.contains(where: { $0.path == selectedRepoPath }) {
            selectedRepoPath = found.first?.path ?? ""
        }
        isProbingGit = false
    }

    private func createSession() {
        isCreating = true
        errorMessage = nil
        Task {
            do {
                let created: ScopedSessionID
                if sessionKind == .chat {
                    created = try await manager.createChatSession(
                        hostId: selectedHostId,
                        harnessId: selectedHarnessId
                    )
                } else if let ws = activeWorkspace {
                    if executionMode == .worktree {
                        created = try await manager.createWorktreeSession(
                            workspace: ws,
                            sourceRepoPath: selectedRepoPath,
                            baseRef: nil,
                            harnessId: selectedHarnessId
                        )
                    } else {
                        created = try await manager.createLocalWorkspaceSession(
                            workspace: ws,
                            harnessId: selectedHarnessId
                        )
                    }
                } else {
                    throw HostConnectionError.notConnected
                }
                onCreated(created)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isCreating = false
        }
    }
}
