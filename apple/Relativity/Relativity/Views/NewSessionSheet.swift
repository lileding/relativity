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
        onCreated: @escaping (ScopedSessionID) -> Void
    ) {
        self.manager = manager
        self.preselectedWorkspace = preselectedWorkspace
        self.initialKind = preselectedWorkspace != nil ? .workspace : initialKind
        self.onCreated = onCreated

        _sessionKind = State(initialValue: preselectedWorkspace != nil ? .workspace : initialKind)
        let defaultHost = preselectedWorkspace?.hostId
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
        NavigationStack {
            Form {
                if preselectedWorkspace == nil && initialKind != .chat {
                    Picker("Kind", selection: $sessionKind) {
                        Text("Workspace").tag(SessionKind.workspace)
                        Text("Global Chat").tag(SessionKind.chat)
                    }
                    .pickerStyle(.segmented)
                }

                if sessionKind == .chat {
                    Picker("Host", selection: $selectedHostId) {
                        ForEach(manager.hosts) { host in
                            HStack {
                                Text(host.displayName)
                                if manager.hostStates[host.id]?.isConnected != true {
                                    Text("(Offline)")
                                }
                            }
                            .tag(host.id)
                        }
                    }
                } else {
                    if manager.workspaces.isEmpty {
                        Text("No workspaces configured yet. Add a workspace first or switch to Global Chat.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Workspace", selection: $selectedWorkspaceId) {
                            ForEach(manager.workspaces) { ws in
                                Text(ws.displayName).tag(Optional(ws.id))
                            }
                        }

                        Picker("Mode", selection: $executionMode) {
                            Text("Local (All Directories)").tag(ExecutionMode.local)
                            Text("Worktree (Single Git Repo)").tag(ExecutionMode.worktree)
                        }
                        .pickerStyle(.segmented)

                        if executionMode == .local, let ws = activeWorkspace {
                            Section("Accessible Directories") {
                                ForEach(ws.directories) { dir in
                                    Text(dir.normalizedPath)
                                        .font(.caption.monospaced())
                                }
                            }
                        } else if executionMode == .worktree {
                            Section("Target Git Repository") {
                                if isProbingGit {
                                    ProgressView("Probing Git repositories...")
                                } else if gitRepos.isEmpty {
                                    Text("No Git repositories detected in this workspace.")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                } else {
                                    Picker("Repository", selection: $selectedRepoPath) {
                                        ForEach(gitRepos) { repo in
                                            Text("\(repo.name) (\(repo.currentBranch ?? "HEAD"))")
                                                .tag(repo.path)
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

                if availableHarnesses.count > 1 {
                    Picker("Harness", selection: $selectedHarnessId) {
                        ForEach(availableHarnesses) { h in
                            Text(h.name).tag(h.id)
                        }
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(sessionKind == .chat ? "New Global Chat" : "New Conversation")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        createSession()
                    }
                    .disabled(isCreateDisabled)
                }
            }
            .task(id: "\(selectedWorkspaceId ?? ""):\(executionMode.rawValue)") {
                if executionMode == .worktree {
                    await probeWorkspaceRepos()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: sessionKind == .chat ? 210 : 340)
        #endif
    }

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
