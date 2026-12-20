import RelativityCore
import SwiftUI

enum SidebarScope: Sendable {
    case all
    case workspacesOnly
    case chatsOnly
}

enum SidebarLayout {
    static let capsuleInset: CGFloat = 10
    #if os(macOS)
    // Match the native sidebar row inset inside the two glass capsules.
    static let capsulePadding: CGFloat = 16 - capsuleInset
    static let statusWidth: CGFloat = 16
    static let workspaceIconSize: CGFloat = 22
    static let workspaceIconSpacing: CGFloat = 8
    #else
    static let workspaceIconSize: CGFloat = 32
    static let workspaceIconSpacing: CGFloat = 10
    static let iOSSessionRowInsets = EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
    static let iOSChildSessionRowInsets = EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
    static let iOSHeaderRowInsets = EdgeInsets(top: 11, leading: 16, bottom: 11, trailing: 14)
    #endif
    static var workspaceTitleLeadingIndent: CGFloat { workspaceIconSize + workspaceIconSpacing }
}

#if os(macOS)
private struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: SidebarLayout.workspaceIconSpacing) {
            configuration.icon.frame(width: SidebarLayout.workspaceIconSize)
            configuration.title
        }
    }
}
#endif

struct SidebarView: View {
    let manager: MultiHostManager
    @Binding var selection: ScopedSessionID?
    var fixedHostId: String? = nil
    var externalHostFilterId: Binding<String?>? = nil
    var scope: SidebarScope = .all
    var showInlineSearch: Bool = true
    var onNewChat: () -> Void
    var onNewWorkspaceSession: (WorkspaceRecord) -> Void
    var onAddWorkspace: (String?) -> Void
    var onEditWorkspace: ((WorkspaceRecord) -> Void)? = nil
    var onRenameSession: ((ScopedSession) -> Void)? = nil
    var onDeleteSession: ((ScopedSession) -> Void)? = nil
    var onOpenHostWindow: ((String) -> Void)? = nil

    @State private var searchText: String = ""
    @State private var collapsedWorkspaceIds: Set<String> = []
    @State private var collapsedProjectIds: Set<String> = []
    @State private var pinErrorMessage: String? = nil

    private var effectiveHostFilter: String? {
        fixedHostId ?? externalHostFilterId?.wrappedValue
    }

    private var showHostSubtitleInAllHosts: Bool {
        fixedHostId == nil && effectiveHostFilter == nil && manager.hosts.count > 1
    }

    private var usesNativeSelection: Bool {
        #if os(macOS)
        return true
        #else
        return scope == .all
        #endif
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

    #if os(macOS)
    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: SidebarLayout.workspaceIconSpacing) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 28, height: 28)
                    .frame(width: SidebarLayout.workspaceIconSize)
                Text("Relativity").font(.title3.weight(.semibold))
            }
            .padding(.horizontal, SidebarLayout.capsulePadding)
            Button(action: onNewChat) {
                Label("New Chat", systemImage: "square.and.pencil")
                    .labelStyle(SidebarLabelStyle())
                    .padding(.horizontal, SidebarLayout.capsulePadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HStack(spacing: SidebarLayout.workspaceIconSpacing) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .frame(width: SidebarLayout.workspaceIconSize)
                TextField("Search", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(width: SidebarLayout.statusWidth)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, SidebarLayout.capsulePadding)
            .frame(height: 30)
            .relativityGlassCapsule()
        }
        .padding(.horizontal, SidebarLayout.capsuleInset)
        .padding(.vertical, 10)
    }
    #endif

    var body: some View {
        let currentGrouping = grouping
        let duplicateKeys = duplicateProjectNameKeys(in: currentGrouping.discoveredProjects)

        Group {
            if usesNativeSelection {
                List(selection: $selection) {
                    listSections(grouping: currentGrouping, duplicateKeys: duplicateKeys)
                }
                #if os(macOS)
                .listStyle(.sidebar)
                .environment(\.defaultMinListRowHeight, 28)
                .safeAreaInset(edge: .top, spacing: 0) {
                    sidebarHeader
                }
                .relativityAutomaticScrollEdges(.top)
                .relativitySoftScrollEdges(.bottom)
                #else
                .listSectionSpacing(14)
                .environment(\.defaultMinListRowHeight, 44)
                .relativityAutomaticScrollEdges(.top)
                .relativitySoftScrollEdges(.bottom)
                #endif
            } else {
                List {
                    listSections(grouping: currentGrouping, duplicateKeys: duplicateKeys)
                }
                #if os(iOS)
                .listSectionSpacing(14)
                .environment(\.defaultMinListRowHeight, 44)
                .relativityAutomaticScrollEdges(.top)
                .relativitySoftScrollEdges(.bottom)
                #else
                .relativitySoftScrollEdges(.all)
                #endif
                .modifier(ConditionalSearchableModifier(enabled: showInlineSearch && scope != .all, text: $searchText, prompt: searchPrompt))
            }
        }
    }

    @ViewBuilder
    private func listSections(
        grouping: WorkspaceGroupingResult,
        duplicateKeys: Set<String>
    ) -> some View {
        let attentionList = scopedAttentionSessions(from: grouping)

        if !attentionList.isEmpty {
            Section {
                ForEach(attentionList) { item in
                    let hostOnline = manager.hostStates[item.hostId]?.isConnected == true
                    Button {
                        revealAndSelect(item, in: grouping)
                    } label: {
                        AttentionShortcutRow(item: item)
                    }
                    .buttonStyle(.plain)
                    .modifier(SessionItemActionsModifier(
                        item: item,
                        isHostOnline: hostOnline,
                        onRename: onRenameSession,
                        onDelete: onDeleteSession
                    ))
                    #if os(iOS)
                    .listRowInsets(SidebarLayout.iOSSessionRowInsets)
                    #endif
                }
            } header: {
                SidebarSectionHeader(title: "Attention")
            }
        }

        if scope == .all || scope == .chatsOnly {
            Section {
                ForEach(grouping.chatSessions) { item in
                    let hostOnline = manager.hostStates[item.hostId]?.isConnected == true
                    Group {
                        if usesNativeSelection {
                            SessionListRow(
                                manager: manager,
                                item: item,
                                showHostSubtitle: showHostSubtitleInAllHosts
                            )
                            .tag(item.id)
                        } else {
                            Button {
                                selection = item.id
                            } label: {
                                SessionListRow(
                                    manager: manager,
                                    item: item,
                                    showHostSubtitle: showHostSubtitleInAllHosts
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .modifier(SessionItemActionsModifier(
                        item: item,
                        isHostOnline: hostOnline,
                        onRename: onRenameSession,
                        onDelete: onDeleteSession
                    ))
                    #if os(iOS)
                    .listRowInsets(SidebarLayout.iOSSessionRowInsets)
                    #endif
                }
                if grouping.chatSessions.isEmpty {
                    Text("No active chats")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        #if os(macOS)
                        .padding(.leading, SidebarLayout.workspaceTitleLeadingIndent)
                        #else
                        .listRowInsets(SidebarLayout.iOSSessionRowInsets)
                        #endif
                }
            } header: {
                #if os(iOS)
                if scope == .all {
                    SidebarSectionHeader(
                        title: "Chats",
                        actionSymbol: "plus",
                        actionLabel: "New Chat",
                        actionHelp: "New Global Chat",
                        onAction: onNewChat
                    )
                    .keyboardShortcut("n", modifiers: .command)
                }
                #else
                SidebarSectionHeader(
                    title: "Chats",
                    actionSymbol: "plus",
                    actionLabel: "New Chat",
                    actionHelp: "New Global Chat",
                    onAction: onNewChat
                )
                #endif
            }
        }

        if scope == .all || scope == .workspacesOnly {
            #if os(iOS)
            if scope == .workspacesOnly && !grouping.groupedWorkspaces.isEmpty {
                ForEach(grouping.groupedWorkspaces) { group in
                    Section {
                        workspaceGroupRows(for: group)
                    }
                }
            } else {
                workspacesFlatSection(grouping: grouping)
            }
            #else
            workspacesFlatSection(grouping: grouping)
            #endif

            if !grouping.discoveredProjects.isEmpty {
                Section {
                    if let pinErrorMessage {
                        Text(pinErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    ForEach(grouping.discoveredProjects) { project in
                        let title = disambiguatedProjectTitle(project, duplicateKeys: duplicateKeys)
                        let expandedBinding = projectBinding(for: project.id)
                        DiscoveredProjectHeaderRow(
                            manager: manager,
                            project: project,
                            title: title,
                            isExpanded: expandedBinding,
                            showHostSubtitle: showHostSubtitleInAllHosts,
                            onPin: { pinProject(project) },
                            onPinAndEdit: { pinProject(project, openEditor: true) }
                        )
                        #if os(iOS)
                        .listRowInsets(SidebarLayout.iOSHeaderRowInsets)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        #endif
                        if expandedBinding.wrappedValue {
                            childSessionRows(sessions: project.sessions)
                        }
                    }
                } header: {
                    SidebarSectionHeader(title: "Discovered Projects")
                }
            }
        }
    }

    @ViewBuilder
    private func workspacesFlatSection(grouping: WorkspaceGroupingResult) -> some View {
        Section {
            if grouping.groupedWorkspaces.isEmpty {
                Button {
                    onAddWorkspace(effectiveHostFilter)
                } label: {
                    Label("Add Workspace...", systemImage: "folder.badge.plus")
                        #if os(macOS)
                        .labelStyle(SidebarLabelStyle())
                        .font(.system(size: 13, weight: .medium))
                        #else
                        .font(.body)
                        #endif
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                #if os(iOS)
                .listRowInsets(SidebarLayout.iOSSessionRowInsets)
                #endif
            } else {
                ForEach(grouping.groupedWorkspaces) { group in
                    workspaceGroupRows(for: group)
                }
            }
        } header: {
            #if os(iOS)
            if scope == .all {
                SidebarSectionHeader(
                    title: "Workspaces",
                    actionSymbol: grouping.groupedWorkspaces.isEmpty ? nil : "folder.badge.plus",
                    actionLabel: "Add Workspace",
                    actionHelp: "Add Workspace",
                    onAction: grouping.groupedWorkspaces.isEmpty ? nil : { onAddWorkspace(effectiveHostFilter) }
                )
            }
            #else
            SidebarSectionHeader(
                title: "Workspaces",
                actionSymbol: grouping.groupedWorkspaces.isEmpty ? nil : "folder.badge.plus",
                actionLabel: "Add Workspace",
                actionHelp: "Add Workspace",
                onAction: grouping.groupedWorkspaces.isEmpty ? nil : { onAddWorkspace(effectiveHostFilter) }
            )
            #endif
        }
    }

    @ViewBuilder
    private func workspaceGroupRows(for group: GroupedWorkspace) -> some View {
        let expandedBinding = workspaceBinding(for: group.id)
        WorkspaceHeaderRow(
            manager: manager,
            group: group,
            isExpanded: expandedBinding,
            showHostSubtitle: showHostSubtitleInAllHosts,
            onNewSession: { onNewWorkspaceSession(group.workspace) },
            onEditWorkspace: onEditWorkspace.map { cb in { cb(group.workspace) } },
            onOpenHostWindow: onOpenHostWindow
        )
        #if os(iOS)
        .listRowInsets(SidebarLayout.iOSHeaderRowInsets)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        #endif
        if expandedBinding.wrappedValue {
            childSessionRows(sessions: group.sessions)
            if group.sessions.isEmpty {
                let isHostOnline = manager.hostStates[group.workspace.hostId]?.isConnected == true
                Button {
                    onNewWorkspaceSession(group.workspace)
                } label: {
                    #if os(macOS)
                    Label("New Conversation", systemImage: "plus")
                        .labelStyle(SidebarLabelStyle())
                    #else
                    Text("New Conversation")
                    #endif
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, SidebarLayout.workspaceTitleLeadingIndent)
                .disabled(!isHostOnline)
                #if os(macOS)
                .buttonStyle(.plain)
                #else
                .listRowInsets(SidebarLayout.iOSSessionRowInsets)
                #endif
            }
        }
    }

    @ViewBuilder
    private func childSessionRows(sessions: [ScopedSession]) -> some View {
        ForEach(sessions) { item in
            let hostOnline = manager.hostStates[item.hostId]?.isConnected == true
            Group {
                if usesNativeSelection {
                    SessionListRow(manager: manager,
                        item: item,
                        leadingIndent: SidebarLayout.workspaceTitleLeadingIndent
                    )
                    .tag(item.id)
                } else {
                    Button {
                        selection = item.id
                    } label: {
                        SessionListRow(manager: manager,
                            item: item,
                            leadingIndent: SidebarLayout.workspaceTitleLeadingIndent
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .modifier(SessionItemActionsModifier(
                item: item,
                isHostOnline: hostOnline,
                onRename: onRenameSession,
                onDelete: onDeleteSession
            ))
            #if os(iOS)
            .listRowInsets(SidebarLayout.iOSChildSessionRowInsets)
            #endif
        }
    }

    private func scopedAttentionSessions(from grouping: WorkspaceGroupingResult) -> [ScopedSession] {
        switch scope {
        case .all:
            return grouping.attentionSessions
        case .workspacesOnly:
            return grouping.attentionSessions.filter { $0.summary.sessionKind == .workspace }
        case .chatsOnly:
            return grouping.attentionSessions.filter { $0.summary.sessionKind == .chat }
        }
    }

    private func revealAndSelect(_ item: ScopedSession, in grouping: WorkspaceGroupingResult) {
        if let ws = grouping.groupedWorkspaces.first(where: { $0.sessions.contains(where: { $0.id == item.id }) }) {
            collapsedWorkspaceIds.remove(ws.id)
        } else if let proj = grouping.discoveredProjects.first(where: { $0.sessions.contains(where: { $0.id == item.id }) }) {
            collapsedProjectIds.remove(proj.id)
        }
        selection = item.id
    }

    private func workspaceBinding(for id: String) -> Binding<Bool> {
        Binding(
            get: { !collapsedWorkspaceIds.contains(id) },
            set: { isOpen in
                if isOpen {
                    collapsedWorkspaceIds.remove(id)
                } else {
                    collapsedWorkspaceIds.insert(id)
                }
            }
        )
    }

    private func projectBinding(for id: String) -> Binding<Bool> {
        Binding(
            get: { !collapsedProjectIds.contains(id) },
            set: { isOpen in
                if isOpen {
                    collapsedProjectIds.remove(id)
                } else {
                    collapsedProjectIds.insert(id)
                }
            }
        )
    }

    private func duplicateProjectNameKeys(in projects: [DiscoveredProject]) -> Set<String> {
        var counts: [String: Int] = [:]
        for p in projects {
            counts["\(p.hostId)::\(p.displayName)", default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    private func disambiguatedProjectTitle(_ project: DiscoveredProject, duplicateKeys: Set<String>) -> String {
        let key = "\(project.hostId)::\(project.displayName)"
        guard duplicateKeys.contains(key) else {
            return project.displayName
        }
        let parent = URL(fileURLWithPath: project.path).deletingLastPathComponent().lastPathComponent
        guard !parent.isEmpty, parent != "/" else {
            return project.displayName
        }
        return "\(parent) / \(project.displayName)"
    }

    private func pinProject(_ project: DiscoveredProject, openEditor: Bool = false) {
        let preservedSelection = selection
        do {
            let record = try manager.pinDiscoveredProject(project)
            pinErrorMessage = nil
            collapsedWorkspaceIds.remove(record.id)
            if let preservedSelection {
                selection = preservedSelection
            }
            if openEditor {
                onEditWorkspace?(record)
            }
        } catch {
            pinErrorMessage = error.localizedDescription
        }
    }

    private var searchPrompt: String {
        switch scope {
        case .all: return "Filter conversations"
        case .workspacesOnly: return "Filter workspaces"
        case .chatsOnly: return "Filter chats"
        }
    }
}

private struct SessionItemActionsModifier: ViewModifier {
    let item: ScopedSession
    let isHostOnline: Bool
    let onRename: ((ScopedSession) -> Void)?
    let onDelete: ((ScopedSession) -> Void)?

    func body(content: Content) -> some View {
        content
            .contextMenu {
                if let onRename {
                    Button {
                        onRename(item)
                    } label: {
                        Label("Rename...", systemImage: "pencil")
                    }
                    .disabled(!isHostOnline)
                }
                if let onDelete {
                    Button(role: .destructive) {
                        onDelete(item)
                    } label: {
                        Label("Delete...", systemImage: "trash")
                    }
                    .disabled(!isHostOnline)
                }
            }
            #if os(iOS)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if let onDelete {
                    Button(role: .destructive) {
                        onDelete(item)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .disabled(!isHostOnline)
                }
                if let onRename {
                    Button {
                        onRename(item)
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    .tint(.accentColor)
                    .disabled(!isHostOnline)
                }
            }
            #endif
    }
}

private struct SidebarSectionHeader: View {
    let title: String
    var actionSymbol: String? = nil
    var actionLabel: String = ""
    var actionHelp: String = ""
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack {
            Text(title)
                #if os(macOS)
                .font(.system(size: 12, weight: .semibold))
                #else
                .font(.subheadline.weight(.semibold))
                #endif
                .foregroundStyle(.secondary)
            Spacer()
            if let actionSymbol, let onAction {
                SectionHeaderButton(
                    symbol: actionSymbol,
                    label: actionLabel,
                    helpText: actionHelp,
                    action: onAction
                )
            }
        }
        #if os(macOS)
        // Native section headers have different insets from the rows below.
        .padding(.leading, 2)
        .padding(.trailing, 10)
        .padding(.top, 8)
        #else
        .padding(.top, 2)
        #endif
    }
}

private struct ConditionalSearchableModifier: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    let prompt: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, prompt: prompt)
        } else {
            content
        }
    }
}

private struct SectionHeaderButton: View {
    let symbol: String
    let label: String
    let helpText: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                #if os(iOS)
                .frame(width: 44, height: 44)
                #else
                .frame(width: 24, height: 24)
                #endif
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { isHovered = $0 }
        .help(helpText)
        #endif
        .accessibilityLabel(label)
    }
}

private struct SidebarRowActionButton: View {
    let symbol: String
    let label: String
    let helpText: String
    var isDisabled: Bool = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                #if os(macOS)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: 28)
                .foregroundStyle(isHovered && !isDisabled ? .primary : .secondary)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovered && !isDisabled ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
                #else
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 30)
                .foregroundStyle(.primary.opacity(isDisabled ? 0.35 : 0.78))
                .background(Color.primary.opacity(0.08), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                #endif
                .opacity(isDisabled ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        #if os(macOS)
        .onHover { isHovered = $0 }
        .help(helpText)
        #endif
        .accessibilityLabel(label)
    }
}

private struct AttentionShortcutRow: View {
    @Environment(\.relativityFontScale) private var rawFontScale
    let item: ScopedSession

    #if os(macOS)
    private var sidebarScale: CGFloat { min(max(rawFontScale, 0.85), 1.35) }
    #endif

    var body: some View {
        let needsApproval = item.summary.runState == .waitingApproval || item.summary.pendingApprovalCount > 0
        HStack(alignment: .center, spacing: 8) {
            #if os(macOS)
            Image(systemName: "bubble.left")
                .frame(width: SidebarLayout.workspaceIconSize)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            #endif
            VStack(alignment: .leading, spacing: 2) {
                Text(item.summary.title)
                    #if os(macOS)
                    .font(.system(size: 13 * sidebarScale, weight: .medium))
                    #else
                    .font(.system(size: 15, weight: .medium))
                    #endif
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(needsApproval ? "Approval needed" : "Running")
                    #if os(macOS)
                    .font(.system(size: 11 * sidebarScale))
                    .foregroundStyle(.secondary)
                    #else
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(needsApproval ? Color.orange : Color.blue)
                    #endif
                    .lineLimit(1)
            }
            .layoutPriority(1)
            SessionStatusGlyph(summary: item.summary)
                #if os(macOS)
            .frame(width: SidebarLayout.statusWidth)
                #endif
        }
        #if os(macOS)
        .frame(minHeight: 38)
        #else
        .frame(minHeight: 34)
        #endif
        .contentShape(Rectangle())
    }
}

private struct SessionListRow: View {
    @Environment(\.relativityFontScale) private var rawFontScale
    let manager: MultiHostManager
    let item: ScopedSession
    var showHostSubtitle = false
    var leadingIndent: CGFloat = 0

    #if os(macOS)
    private var sidebarScale: CGFloat { min(max(rawFontScale, 0.85), 1.35) }
    #endif

    private var hostName: String? {
        guard showHostSubtitle else { return nil }
        return manager.host(for: item.hostId)?.displayName
    }

    private var hostState: HostConnectionState {
        manager.hostStates[item.hostId] ?? .disconnected
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            #if os(macOS)
            Image(systemName: "bubble.left")
                .frame(width: SidebarLayout.workspaceIconSize)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            #endif
            VStack(alignment: .leading, spacing: 2) {
                Text(item.summary.title)
                    #if os(macOS)
                    .font(.system(size: 13 * sidebarScale, weight: .medium))
                    #else
                    .font(.system(size: 15, weight: .regular))
                    #endif
                    #if os(macOS)
                    .lineLimit(1)
                    .help(item.summary.title)
                    #else
                    .lineLimit(2)
                    #endif
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let hostName {
                    #if os(macOS)
                    Text(hostName)
                        .font(.system(size: 11 * sidebarScale))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    #else
                    HStack(spacing: 5) {
                        Circle()
                            .fill(hostState.statusColor)
                            .frame(width: 6, height: 6)
                        Text(hostName)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    #endif
                }
            }
            .layoutPriority(1)
            if item.summary.runState != .idle || item.summary.pendingApprovalCount > 0 {
                SessionStatusGlyph(summary: item.summary)
                    #if os(macOS)
                .frame(width: SidebarLayout.statusWidth)
                    #endif
            } else {
                #if os(iOS)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                #endif
            }
        }
        .padding(.leading, leadingIndent)
        #if os(macOS)
        .frame(minHeight: hostName == nil ? 24 : 36)
        #else
        .frame(minHeight: hostName == nil ? 24 : 34)
        #endif
    }
}

private struct SessionStatusGlyph: View {
    let summary: SessionSummary

    var body: some View {
        if summary.pendingApprovalCount > 0 || summary.runState == .waitingApproval {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityLabel("Approval needed")
        } else if summary.runState == .running {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Running")
        } else if summary.runState == .crashed {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.red)
                .accessibilityLabel("Crashed")
        }
    }
}

private struct WorkspaceHeaderRow: View {
    @Environment(\.relativityFontScale) private var rawFontScale
    let manager: MultiHostManager
    let group: GroupedWorkspace
    @Binding var isExpanded: Bool
    let showHostSubtitle: Bool
    let onNewSession: () -> Void
    let onEditWorkspace: (() -> Void)?
    var onOpenHostWindow: ((String) -> Void)?

    @State private var isHovered = false

    #if os(macOS)
    private var sidebarScale: CGFloat { min(max(rawFontScale, 0.85), 1.35) }
    #endif

    private var host: HostProfile? {
        manager.host(for: group.workspace.hostId)
    }

    private var hostState: HostConnectionState {
        manager.hostStates[group.workspace.hostId] ?? .disconnected
    }

    private var isHostOnline: Bool {
        hostState.isConnected
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(alignment: .center, spacing: SidebarLayout.workspaceIconSpacing) {
                    #if os(macOS)
                    Image(systemName: group.workspace.icon)
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(isHostOnline ? group.workspace.accentColor.swiftUIColor : .secondary)
                        .frame(
                            width: SidebarLayout.workspaceIconSize,
                            height: SidebarLayout.workspaceIconSize,
                            alignment: .center
                        )
                    #else
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(group.workspace.accentColor.swiftUIColor.opacity(isHostOnline ? 0.18 : 0.12))
                            .frame(
                                width: SidebarLayout.workspaceIconSize,
                                height: SidebarLayout.workspaceIconSize
                            )
                        Image(systemName: group.workspace.icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(
                                isHostOnline
                                    ? group.workspace.accentColor.swiftUIColor
                                    : group.workspace.accentColor.swiftUIColor.opacity(0.78)
                            )
                    }
                    #endif
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.workspace.displayName)
                            #if os(macOS)
                        .font(.system(size: 13 * sidebarScale, weight: .medium))
                        .foregroundStyle(isHostOnline ? .primary : .secondary)
                        .truncationMode(.tail)
                            #else
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isHostOnline ? Color.primary : Color.primary.opacity(0.84))
                        .truncationMode(.middle)
                            #endif
                            .lineLimit(1)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        #if os(macOS)
                        if showHostSubtitle, let host {
                            Text(host.displayName)
                                .font(.system(size: 11 * sidebarScale))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        #else
                        if let host, showHostSubtitle || !isHostOnline || !isExpanded {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(hostState.statusColor)
                                    .frame(width: 6, height: 6)
                                Text(host.displayName)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if !isExpanded && !group.sessions.isEmpty {
                                    Text("(\(group.sessions.count))")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        #endif
                    }
                    .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            #if os(macOS)
            .help(group.workspace.displayName)
            #endif
            .buttonStyle(.plain)

            #if os(macOS)
            HStack(spacing: 4) {
                if let onEditWorkspace {
                    SidebarRowActionButton(
                        symbol: "pencil",
                        label: "Edit Workspace",
                        helpText: "Edit Workspace...",
                        action: onEditWorkspace
                    )
                }
                SidebarRowActionButton(
                    symbol: "plus",
                    label: "New Conversation",
                    helpText: "New Conversation",
                    isDisabled: !isHostOnline,
                    action: onNewSession
                )
            }
            .padding(.trailing, -6)
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(!isHovered)
            #else
            SidebarRowActionButton(
                symbol: "plus",
                label: "New Conversation",
                helpText: "New Conversation",
                isDisabled: !isHostOnline,
                action: onNewSession
            )
            #endif
        }
        #if os(macOS)
        .padding(.vertical, 2)
        #endif
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete", role: .destructive) {
                try? manager.deleteWorkspace(id: group.workspace.id)
            }
            if let onEditWorkspace {
                Button("Edit", action: onEditWorkspace)
                    .tint(.accentColor)
            }
        }
        #endif
        .contextMenu {
            Button("New Conversation", action: onNewSession)
                .disabled(!isHostOnline)
            if let onEditWorkspace {
                Button("Edit Workspace...", action: onEditWorkspace)
            }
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

private struct DiscoveredProjectHeaderRow: View {
    @Environment(\.relativityFontScale) private var rawFontScale
    let manager: MultiHostManager
    let project: DiscoveredProject
    let title: String
    @Binding var isExpanded: Bool
    let showHostSubtitle: Bool
    let onPin: () -> Void
    let onPinAndEdit: () -> Void

    @State private var isHovered = false

    #if os(macOS)
    private var sidebarScale: CGFloat { min(max(rawFontScale, 0.85), 1.35) }
    #endif

    private var host: HostProfile? {
        manager.host(for: project.hostId)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(alignment: .center, spacing: SidebarLayout.workspaceIconSpacing) {
                    #if os(macOS)
                    Image(systemName: "folder")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(
                            width: SidebarLayout.workspaceIconSize,
                            height: SidebarLayout.workspaceIconSize,
                            alignment: .center
                        )
                    #else
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                            .frame(
                                width: SidebarLayout.workspaceIconSize,
                                height: SidebarLayout.workspaceIconSize
                            )
                        Image(systemName: "folder")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    #endif
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            #if os(macOS)
                        .font(.system(size: 13 * sidebarScale, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                            #else
                        .font(.system(size: 15.5, weight: .semibold))
                        .lineLimit(nil)
                            #endif
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if showHostSubtitle, let host {
                            Text(host.displayName)
                                #if os(macOS)
                                .font(.system(size: 11 * sidebarScale))
                                #else
                                .font(.caption)
                                #endif
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            #if os(macOS)
            .help("\(title)\n\(project.path)")
            #endif
            .buttonStyle(.plain)

            #if os(macOS)
            HStack(spacing: 4) {
                SidebarRowActionButton(
                    symbol: "pencil",
                    label: "Pin and Edit Workspace",
                    helpText: "Pin & Edit Workspace...",
                    action: onPinAndEdit
                )
                SidebarRowActionButton(
                    symbol: "pin",
                    label: "Pin to Workspaces",
                    helpText: "Pin to Workspaces",
                    action: onPin
                )
            }
            .padding(.trailing, -6)
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(!isHovered)
            #else
            HStack(spacing: 4) {
                SidebarRowActionButton(
                    symbol: "pencil",
                    label: "Pin and Edit Workspace",
                    helpText: "Pin & Edit Workspace...",
                    action: onPinAndEdit
                )
            }
            #endif
        }
        #if os(macOS)
        .padding(.vertical, 2)
        #endif
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { isHovered = $0 }
        #else
        .swipeActions(edge: .trailing) {
            Button("Edit", action: onPinAndEdit)
                .tint(.accentColor)
            Button("Pin", action: onPin)
                .tint(.secondary)
        }
        #endif
        .contextMenu {
            Button("Pin & Edit Workspace...", action: onPinAndEdit)
            Button("Pin to Workspaces", action: onPin)
            Button("Copy Project Path") {
                PlatformClipboard.copy(project.path)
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

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.summary.title)
                    #if os(macOS)
                    .font(.system(size: 13, weight: .medium))
                    #else
                    .font(.body)
                    #endif
                    #if os(macOS)
                    .lineLimit(1)
                    .help(item.summary.title)
                    #else
                    .lineLimit(2)
                    #endif

                if showHostBadge {
                    HStack(spacing: 6) {
                        if let host {
                            Text(host.displayName)
                                #if os(macOS)
                                .font(.system(size: 11))
                                #else
                                .font(.footnote)
                                #endif
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if item.summary.sessionKind == .workspace {
                            Text(URL(fileURLWithPath: item.summary.cwd).lastPathComponent)
                                #if os(macOS)
                                .font(.system(size: 11, design: .monospaced))
                                #else
                                .font(.caption2.monospaced())
                                #endif
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            Spacer(minLength: 6)
            SessionStatusGlyph(summary: item.summary)
        }
        .padding(.vertical, 2)
    }
}
