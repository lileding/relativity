import RelativityCore
import SwiftUI

enum SidebarScope: Sendable {
    case all
    case workspacesOnly
    case chatsOnly
}

struct SidebarView: View {
    let manager: MultiHostManager
    @Binding var selection: ScopedSessionID?
    var fixedHostId: String? = nil
    var externalHostFilterId: Binding<String?>? = nil
    var scope: SidebarScope = .all
    var onNewChat: () -> Void
    var onNewWorkspaceSession: (WorkspaceRecord) -> Void
    var onAddWorkspace: () -> Void
    var onOpenHostWindow: ((String) -> Void)? = nil

    @State private var hostFilterId: String? = nil
    @State private var searchText: String = ""

    private var effectiveHostFilter: String? {
        fixedHostId ?? externalHostFilterId?.wrappedValue ?? hostFilterId
    }

    private var grouping: WorkspaceGroupingResult {
        let filteredSessions = manager.allScopedSessions.filter { item in
            if let f = effectiveHostFilter, item.hostId != f {
                return false
            }
            if !searchText.isEmpty {
                let q = searchText.lowercased()
                return item.summary.title.lowercased().contains(q)
                    || item.summary.cwd.lowercased().contains(q)
            }
            return true
        }
        let filteredWorkspaces = manager.workspaces.filter { ws in
            if let f = effectiveHostFilter, ws.hostId != f {
                return false
            }
            return true
        }
        return WorkspaceGroupingEngine.group(sessions: filteredSessions, workspaces: filteredWorkspaces)
    }

    var body: some View {
        List {
            if scope == .all {
                HStack(spacing: 8) {
                    Button(action: onNewChat) {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.pencil")
                                .font(.system(size: 14, weight: .semibold))
                            Text("New Chat")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)

                    Button(action: onAddWorkspace) {
                        HStack(spacing: 6) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 14, weight: .semibold))
                            Text("Workspace")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 6, trailing: 10))
                .listRowBackground(Color.clear)
            }

            if fixedHostId == nil && externalHostFilterId == nil && manager.hosts.count > 1 {
                hostFilterSection
            }

            let attentionList: [ScopedSession] = {
                switch scope {
                case .all:
                    return grouping.attentionSessions
                case .workspacesOnly:
                    return grouping.attentionSessions.filter { $0.summary.sessionKind == .workspace }
                case .chatsOnly:
                    return grouping.attentionSessions.filter { $0.summary.sessionKind == .chat }
                }
            }()

            if !attentionList.isEmpty {
                Section("Attention") {
                    ForEach(attentionList) { item in
                        SelectableSessionRow(
                            manager: manager,
                            item: item,
                            showHostBadge: fixedHostId == nil,
                            isSelected: selection == item.id
                        ) {
                            selection = item.id
                        }
                    }
                }
            }

            if scope == .all || scope == .chatsOnly {
                Section {
                    ForEach(grouping.chatSessions) { item in
                        SelectableSessionRow(
                            manager: manager,
                            item: item,
                            showHostBadge: fixedHostId == nil,
                            isSelected: selection == item.id
                        ) {
                            selection = item.id
                        }
                    }
                    if grouping.chatSessions.isEmpty {
                        if scope == .chatsOnly {
                            Button {
                                onNewChat()
                            } label: {
                                Label("New Chat", systemImage: "square.and.pencil")
                                    .font(.subheadline)
                            }
                        } else {
                            Text("No active chats")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    HStack {
                        Text("Chats")
                        Spacer()
                        Button {
                            onNewChat()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New Global Chat")
                    }
                }
            }

            if scope == .all || scope == .workspacesOnly {
                Section {
                    ForEach(grouping.groupedWorkspaces) { group in
                        WorkspaceSectionRow(
                            manager: manager,
                            group: group,
                            selection: $selection,
                            showHostBadge: fixedHostId == nil,
                            onNewSession: { onNewWorkspaceSession(group.workspace) },
                            onOpenHostWindow: onOpenHostWindow
                        )
                    }
                    if grouping.groupedWorkspaces.isEmpty {
                        Button {
                            onAddWorkspace()
                        } label: {
                            Label("Add Workspace", systemImage: "folder.badge.plus")
                                .font(.subheadline)
                        }
                    }
                } header: {
                    HStack {
                        Text("Workspaces")
                        Spacer()
                        Button {
                            onAddWorkspace()
                        } label: {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Add Workspace")
                    }
                }

                if !grouping.discoveredProjects.isEmpty {
                    Section("Discovered Projects") {
                        ForEach(grouping.discoveredProjects) { project in
                            DisclosureGroup {
                                ForEach(project.sessions) { item in
                                    SelectableSessionRow(
                                        manager: manager,
                                        item: item,
                                        showHostBadge: fixedHostId == nil,
                                        isSelected: selection == item.id
                                    ) {
                                        selection = item.id
                                    }
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(project.displayName)
                                            .font(.subheadline.weight(.medium))
                                        Text(project.path)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button("Pin") {
                                        _ = try? manager.pinDiscoveredProject(project)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: searchPrompt)
        #if os(macOS)
        .listStyle(.sidebar)
        #endif
    }

    private var searchPrompt: String {
        switch scope {
        case .all: return "Filter conversations"
        case .workspacesOnly: return "Filter workspaces"
        case .chatsOnly: return "Filter chats"
        }
    }

    private var hostFilterSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                FilterChip(title: "All Hosts", isSelected: hostFilterId == nil) {
                    hostFilterId = nil
                }
                ForEach(manager.hosts) { host in
                    FilterChip(
                        title: host.displayName,
                        color: host.accentColor.swiftUIColor,
                        isOnline: manager.hostStates[host.id]?.isConnected == true,
                        isSelected: hostFilterId == host.id
                    ) {
                        hostFilterId = (hostFilterId == host.id) ? nil : host.id
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
    }
}

private struct FilterChip: View {
    let title: String
    var color: Color = .accentColor
    var isOnline: Bool = true
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(isOnline ? color : .gray)
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? color.opacity(0.22) : Color.primary.opacity(0.06), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? color : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct SelectableSessionRow: View {
    let manager: MultiHostManager
    let item: ScopedSession
    let showHostBadge: Bool
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            SessionRowView(manager: manager, item: item, showHostBadge: showHostBadge)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? Color.primary.opacity(0.10) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isSelected ? Color.primary.opacity(0.12) : Color.clear, lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
    }
}

private struct WorkspaceSectionRow: View {
    let manager: MultiHostManager
    let group: GroupedWorkspace
    @Binding var selection: ScopedSessionID?
    let showHostBadge: Bool
    let onNewSession: () -> Void
    var onOpenHostWindow: ((String) -> Void)?

    private var host: HostProfile? {
        manager.host(for: group.workspace.hostId)
    }

    private var isHostOnline: Bool {
        manager.hostStates[group.workspace.hostId]?.isConnected == true
    }

    var body: some View {
        DisclosureGroup {
            ForEach(group.sessions) { item in
                SelectableSessionRow(
                    manager: manager,
                    item: item,
                    showHostBadge: false,
                    isSelected: selection == item.id
                ) {
                    selection = item.id
                }
            }
            if group.sessions.isEmpty {
                Button("Start Conversation", action: onNewSession)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: group.workspace.icon)
                    .foregroundStyle(isHostOnline ? group.workspace.accentColor.swiftUIColor : .gray)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(group.workspace.displayName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isHostOnline ? .primary : .secondary)
                        if showHostBadge, let host {
                            HostBadge(name: host.displayName, color: host.accentColor, isOnline: isHostOnline)
                        }
                    }
                    Text("\(group.workspace.directories.count) dir · \(group.sessions.count) conv")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onNewSession) {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!isHostOnline)
            }
            .contextMenu {
                Button("New Conversation", action: onNewSession)
                    .disabled(!isHostOnline)
                if let onOpenHostWindow {
                    Button("Open Host Window") {
                        onOpenHostWindow(group.workspace.hostId)
                    }
                }
                Button("Delete Workspace", role: .destructive) {
                    try? manager.deleteWorkspace(id: group.workspace.id)
                }
            }
        }
    }
}

struct SessionRowView: View {
    let manager: MultiHostManager
    let item: ScopedSession
    let showHostBadge: Bool

    private var host: HostProfile? {
        manager.host(for: item.hostId)
    }

    private var isHostOnline: Bool {
        manager.hostStates[item.hostId]?.isConnected == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(item.summary.runState.badgeColor)
                    .frame(width: 7, height: 7)
                Text(item.summary.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if item.summary.pendingApprovalCount > 0 {
                    Image(systemName: "hand.raised.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 6) {
                if showHostBadge, let host {
                    HostBadge(name: host.displayName, color: host.accentColor, isOnline: isHostOnline)
                }
                if item.summary.executionMode == .worktree, let branch = item.summary.worktreeBranch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.teal)
                        .lineLimit(1)
                } else if item.summary.sessionKind == .workspace {
                    Text("local")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(item.summary.harnessId)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}
