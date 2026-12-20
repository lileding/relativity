import RelativityCore
import SwiftUI

#if os(iOS)
enum SidebarScope: Sendable {
    case all
    case workspacesOnly
    case chatsOnly
}
#endif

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
// A session can be visible in several sections, but only one row owns selection.
private enum SidebarSource: Hashable {
    case approval, pinned, recent
    case project(String)
}
private struct SidebarSelection: Hashable {
    let session: ScopedSessionID
    let source: SidebarSource
}

// List uses ForEach identity to reuse cells, independently of selection tags.
private struct SidebarRow: Identifiable {
    let item: ScopedSession
    let source: SidebarSource
    var id: SidebarSelection { SidebarSelection(session: item.id, source: source) }
}

// Keep native keyboard selection, but draw only the inset highlight for each row.
private struct SidebarHighlightStyle: NSViewRepresentable {
    final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var ancestor = superview
            while let view = ancestor {
                if let table = view as? NSTableView {
                    table.selectionHighlightStyle = .none
                    return
                }
                ancestor = view.superview
            }
        }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ nsView: Marker, context: Context) {}
}

struct SidebarView: View {
    let manager: MultiHostManager
    @Binding var selection: ScopedSessionID?
    var fixedHostId: String? = nil
    var externalHostFilterId: Binding<String?>? = nil
    var onNewChat: () -> Void
    var onNewWorkspaceSession: (WorkspaceRecord) -> Void
    var onAddWorkspace: (String?) -> Void
    var onEditWorkspace: ((WorkspaceRecord) -> Void)? = nil
    var onRenameSession: ((ScopedSession) -> Void)? = nil
    var onDeleteSession: ((ScopedSession) -> Void)? = nil
    var onOpenHostWindow: ((String) -> Void)? = nil

    @Environment(\.relativityFontScale) private var scale
    @AppStorage("relativity.sidebar.pinned") private var pinnedData = Data()
    @AppStorage("relativity.sidebar.showPinned") private var showPinned = true
    @AppStorage("relativity.sidebar.showRecent") private var showRecent = true
    @AppStorage("relativity.sidebar.showProjects") private var showProjects = true
    @State private var pins: [ScopedSessionID] = []
    @State private var expanded: Set<String> = []
    @State private var showAllRecent = false
    @State private var search = ""
    @State private var clickedRow: SidebarSelection?
    @State private var sidebarError: String?
    @State private var hoveredProject: String?

    private var sidebarFont: Font { .system(size: 13 * scale) }
    private var hostID: String? { fixedHostId ?? externalHostFilterId?.wrappedValue }
    private var searching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    // Leave the native sidebar its vertical row padding.
    private var rowHeight: CGFloat { max(20, ceil(17 * scale) + 3) }

    var body: some View {
        let host = hostID
        let sections = MacSidebarSections(
            sessions: manager.allScopedSessions.filter { host == nil || $0.hostId == host },
            pinnedIDs: pins,
            workspaces: manager.workspaces.filter { host == nil || $0.hostId == host },
            approvalIDs: Set(
                manager.pendingApprovals.map { ScopedSessionID(hostId: $0.hostId, sessionId: $0.sessionId) }),
            query: search)
        let recent = sections.recent.prefix(showAllRecent || searching ? sections.recent.count : 6)
        let active = selectedRow(in: sections, recent: recent)
        let rowSelection = Binding<SidebarSelection?>(
            get: { active },
            set: { row in
                // Filtering or collapsing the list must not close the open conversation.
                guard let row else { return }
                clickedRow = row
                selection = row.session
            })

        List(selection: rowSelection) {
            if !sections.approvals.isEmpty {
                Text("Needs approval")
                    .font(sidebarFont)
                    .foregroundStyle(.primary.opacity(0.7))
                    .selectionDisabled()
                conversations(sections.approvals, source: .approval, active: active)
            }
            sectionHeader("Pinned", isOpen: $showPinned)
                .background { SidebarHighlightStyle().allowsHitTesting(false) }
            if showPinned || searching {
                conversations(sections.pinned, source: .pinned, active: active)
            }

            HStack(spacing: 0) {
                sectionHeader("Recent", isOpen: $showRecent)
                if !searching && showRecent && sections.recent.count > 6 {
                    Button {
                        showAllRecent.toggle()
                    } label: {
                        Image(systemName: showAllRecent ? "chevron.up" : "ellipsis")
                            .frame(width: SidebarLayout.statusWidth + 12, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, -6)
                    .help(showAllRecent ? "Show fewer conversations" : "Show all conversations")
                    .accessibilityLabel(showAllRecent ? "Show fewer conversations" : "Show all conversations")
                }
            }
            .selectionDisabled()
            if showRecent || searching {
                conversations(recent, source: .recent, active: active)
            }

            HStack(spacing: 0) {
                sectionHeader("Projects", isOpen: $showProjects)
                Button {
                    onAddWorkspace(hostID)
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .frame(width: SidebarLayout.statusWidth + 12, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.trailing, -6)
                .help("Add Workspace")
                .accessibilityLabel("Add Workspace")
            }
            .selectionDisabled()
            if showProjects || searching {
                projectRows(sections.projects, active: active)
            }
        }
        .listStyle(.sidebar)
        .environment(\.defaultMinListRowHeight, rowHeight)
        .safeAreaInset(edge: .top, spacing: 0) { searchBar }
        .font(sidebarFont)
        .relativityAutomaticScrollEdges(.top)
        .relativitySoftScrollEdges(.bottom)
        .onChange(of: pinnedData, initial: true) { _, data in
            do {
                pins = data.isEmpty ? [] : try JSONDecoder().decode([ScopedSessionID].self, from: data)
            } catch {
                sidebarError = error.localizedDescription
            }
        }
        .alert("Sidebar", isPresented: Binding(get: { sidebarError != nil }, set: { if !$0 { sidebarError = nil } })) {
            Button("OK") { sidebarError = nil }
        } message: {
            Text(sidebarError ?? "")
        }
    }

    private func selectedRow(in sections: MacSidebarSections, recent: ArraySlice<ScopedSession>) -> SidebarSelection? {
        guard let selection else { return nil }
        var locations: [SidebarSource] = []
        if (showPinned || searching) && sections.pinned.contains(where: { $0.id == selection }) {
            locations.append(.pinned)
        }
        if (showRecent || searching) && recent.contains(where: { $0.id == selection }) {
            locations.append(.recent)
        }
        if showProjects || searching {
            for group in sections.projects.groupedWorkspaces where expanded.contains(group.id) {
                if group.sessions.contains(where: { $0.id == selection }) { locations.append(.project(group.id)) }
            }
            for project in sections.projects.discoveredProjects where expanded.contains(project.id) {
                if project.sessions.contains(where: { $0.id == selection }) { locations.append(.project(project.id)) }
            }
        }
        if sections.approvals.contains(where: { $0.id == selection }) { locations.append(.approval) }
        if let clickedRow, clickedRow.session == selection, locations.contains(clickedRow.source) { return clickedRow }
        return locations.first.map { SidebarSelection(session: selection, source: $0) }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: SidebarLayout.workspaceIconSpacing) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .frame(width: SidebarLayout.workspaceIconSize)
                TextField("Search", text: $search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, SidebarLayout.capsulePadding)
            .frame(minHeight: max(32, rowHeight))
            .relativityGlassCapsule()
            Button(action: onNewChat) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 15))
                    .frame(width: max(32, rowHeight), height: max(32, rowHeight))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .relativityGlassCapsule(interactive: true)
            .help("New Chat (⌘N)")
            .accessibilityLabel("New Chat")
        }
        .padding(.horizontal, SidebarLayout.capsuleInset)
        .padding(.vertical, 10)
    }

    private func sectionHeader(_ title: String, isOpen: Binding<Bool>) -> some View {
        Button {
            isOpen.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isOpen.wrappedValue || searching ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12)
                Text(title)
                    .font(sidebarFont)
            }
            .frame(maxWidth: .infinity, minHeight: rowHeight + 9, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary.opacity(0.7))
        .disabled(searching)
        .accessibilityValue(isOpen.wrappedValue || searching ? "Expanded" : "Collapsed")
        .selectionDisabled()
    }

    private func togglePin(_ id: ScopedSessionID) {
        var updated = pins
        if updated.contains(id) { updated.removeAll { $0 == id } } else { updated.insert(id, at: 0) }
        do {
            pinnedData = try JSONEncoder().encode(updated)
            if updated.contains(id) { showPinned = true }
        } catch {
            sidebarError = error.localizedDescription
        }
    }

    private func conversations(
        _ sessions: some RandomAccessCollection<ScopedSession>, source: SidebarSource, active: SidebarSelection?
    ) -> some View {
        ForEach(sessions.map { SidebarRow(item: $0, source: source) }) { row in
            if case .project = source {
                conversation(row, selected: row.id == active)
                    .padding(.leading, SidebarLayout.workspaceTitleLeadingIndent)
                    .background(alignment: .leading) {
                        Path { path in
                            let x = SidebarLayout.workspaceIconSize / 2
                            let y = rowHeight / 2
                            path.move(to: CGPoint(x: x, y: -6))
                            path.addLine(to: CGPoint(x: x, y: row.item.id == sessions.last?.id ? y : rowHeight + 6))
                            path.move(to: CGPoint(x: x, y: y))
                            path.addLine(to: CGPoint(x: x + 12, y: y))
                        }
                        .stroke(.secondary.opacity(0.45), lineWidth: 1)
                        .allowsHitTesting(false)
                    }
            } else {
                conversation(row, selected: row.id == active)
            }
        }
    }

    private func conversation(_ row: SidebarRow, selected: Bool) -> some View {
        let item = row.item
        let source = row.source
        let approval = source == .approval
        let pinned = pins.contains(item.id)
        let online = manager.hostStates[item.hostId]?.isConnected == true
        let symbol = approval ? "hand.raised.fill" : source == .pinned ? "pin.fill" : "bubble.left"
        return HStack(spacing: SidebarLayout.workspaceIconSpacing) {
            Image(systemName: symbol)
                .rotationEffect(.degrees(source == .pinned ? 42 : 0))
                .foregroundStyle(approval ? Color.orange : Color.primary.opacity(0.65))
                .frame(width: SidebarLayout.workspaceIconSize)
                .accessibilityHidden(true)
            Text(item.summary.title)
                .font(sidebarFont)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !approval && (item.summary.runState != .idle || item.summary.pendingApprovalCount > 0) {
                SessionStatusGlyph(summary: item.summary)
                    .frame(width: SidebarLayout.statusWidth)
            }
        }
        .frame(height: rowHeight)
        .background {
            if approval || selected {
                let tint = approval ? Color.orange : Color.blue
                RoundedRectangle(cornerRadius: 8)
                    .fill(tint.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.32)))
                    .padding(.vertical, -3)
                    .padding(.horizontal, -6)
            }
        }
        .contentShape(Rectangle())
        .help(item.summary.title)
        .tag(row.id)
        .contextMenu {
            Button {
                togglePin(item.id)
            } label: {
                Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin")
            }
            if let onRenameSession {
                Button("Rename...") { onRenameSession(item) }.disabled(!online)
            }
            if let onDeleteSession {
                Button("Delete...", role: .destructive) { onDeleteSession(item) }.disabled(!online)
            }
        }
    }

    @ViewBuilder
    private func projectRows(_ groups: WorkspaceGroupingResult, active: SidebarSelection?) -> some View {
        let names = Dictionary(grouping: groups.discoveredProjects, by: \.displayName)
        ForEach(groups.groupedWorkspaces) { group in
            let workspace = group.workspace
            let online = manager.hostStates[workspace.hostId]?.isConnected == true
            projectHeader(
                id: group.id, title: workspace.displayName, hostID: workspace.hostId,
                symbol: workspace.icon, color: workspace.accentColor.swiftUIColor,
                path: workspace.primaryPath, actionSymbol: "plus", actionName: "New Conversation",
                enabled: online, action: { onNewWorkspaceSession(workspace) }
            )
            .contextMenu {
                Button("New Conversation") { onNewWorkspaceSession(workspace) }.disabled(!online)
                if let onEditWorkspace { Button("Edit Workspace...") { onEditWorkspace(workspace) } }
                if let onOpenHostWindow { Button("Open Host Window") { onOpenHostWindow(workspace.hostId) } }
                Button("Delete Workspace", role: .destructive) {
                    do { try manager.deleteWorkspace(id: group.id) } catch { sidebarError = error.localizedDescription }
                }
            }
            if expanded.contains(group.id) {
                if group.sessions.isEmpty {
                    Button("New Conversation") { onNewWorkspaceSession(workspace) }
                        .font(sidebarFont)
                        .buttonStyle(.plain)
                        .disabled(!online)
                        .padding(.leading, SidebarLayout.workspaceTitleLeadingIndent)
                        .selectionDisabled()
                }
                conversations(group.sessions, source: .project(group.id), active: active)
            }
        }
        ForEach(groups.discoveredProjects) { project in
            let parent = URL(fileURLWithPath: project.path).deletingLastPathComponent().lastPathComponent
            let title =
                names[project.displayName]?.count == 1 || parent.isEmpty || parent == "/"
                ? project.displayName : "\(parent) / \(project.displayName)"
            projectHeader(
                id: project.id, title: title, hostID: project.hostId,
                symbol: "folder.fill", color: .cyan, path: project.path,
                actionSymbol: "pin", actionName: "Add to Workspaces", enabled: true,
                action: { saveProject(project) }
            )
            .contextMenu {
                Button("Add to Workspaces") { saveProject(project) }
                Button("Add and Edit Workspace...") { saveProject(project, then: onEditWorkspace) }
                Button("Copy Project Path") { PlatformClipboard.copy(project.path) }
                if let onOpenHostWindow { Button("Open Host Window") { onOpenHostWindow(project.hostId) } }
            }
            if expanded.contains(project.id) {
                conversations(project.sessions, source: .project(project.id), active: active)
            }
        }
    }

    private func saveProject(_ project: DiscoveredProject, then edit: ((WorkspaceRecord) -> Void)? = nil) {
        do {
            let record = try manager.pinDiscoveredProject(project)
            expanded.remove(project.id)
            expanded.insert(record.id)
            edit?(record)
        } catch {
            sidebarError = error.localizedDescription
        }
    }

    private func projectHeader(
        id: String, title: String, hostID: String, symbol: String, color: Color,
        path: String?, actionSymbol: String, actionName: String, enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let open = expanded.contains(id)
        let host = manager.host(for: hostID)?.displayName
        let tooltip = [title, host, path].compactMap { $0 }.joined(separator: "\n")
        let hovered = hoveredProject == id
        return Button {
            if open { expanded.remove(id) } else { expanded.insert(id) }
        } label: {
            HStack(spacing: SidebarLayout.workspaceIconSpacing) {
                Image(systemName: symbol)
                    .font(.system(size: 17))
                    .foregroundStyle(manager.hostStates[hostID]?.isConnected == true ? color : .secondary)
                    .frame(width: SidebarLayout.workspaceIconSize)
                Text(title)
                    .font(sidebarFont)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.65))
                    .frame(width: SidebarLayout.statusWidth)
                    .padding(.leading, 22)
            }
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .overlay(alignment: .trailing) {
            Button(action: action) {
                Image(systemName: actionSymbol)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 17)
            .help(actionName)
            .accessibilityLabel(actionName)
            .disabled(!enabled)
            .opacity(hovered ? 1 : 0)
            .allowsHitTesting(hovered)
        }
        .onHover { inside in
            if inside { hoveredProject = id } else if hoveredProject == id { hoveredProject = nil }
        }
        .selectionDisabled()
    }
}

#else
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
        return scope == .all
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
        let currentGrouping = grouping
        let duplicateKeys = duplicateProjectNameKeys(in: currentGrouping.discoveredProjects)

        Group {
            if usesNativeSelection {
                List(selection: $selection) {
                    listSections(grouping: currentGrouping, duplicateKeys: duplicateKeys)
                }
                .listSectionSpacing(14)
                .environment(\.defaultMinListRowHeight, 44)
                .relativityAutomaticScrollEdges(.top)
                .relativitySoftScrollEdges(.bottom)
            } else {
                List {
                    listSections(grouping: currentGrouping, duplicateKeys: duplicateKeys)
                }
                .listSectionSpacing(14)
                .environment(\.defaultMinListRowHeight, 44)
                .relativityAutomaticScrollEdges(.top)
                .relativitySoftScrollEdges(.bottom)
                .modifier(
                    ConditionalSearchableModifier(
                        enabled: showInlineSearch && scope != .all, text: $searchText, prompt: searchPrompt))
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
                    .modifier(
                        SessionItemActionsModifier(
                            item: item,
                            isHostOnline: hostOnline,
                            onRename: onRenameSession,
                            onDelete: onDeleteSession
                        )
                    )
                    .listRowInsets(SidebarLayout.iOSSessionRowInsets)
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
                    .modifier(
                        SessionItemActionsModifier(
                            item: item,
                            isHostOnline: hostOnline,
                            onRename: onRenameSession,
                            onDelete: onDeleteSession
                        )
                    )
                    .listRowInsets(SidebarLayout.iOSSessionRowInsets)
                }
                if grouping.chatSessions.isEmpty {
                    Text("No active chats")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .listRowInsets(SidebarLayout.iOSSessionRowInsets)
                }
            } header: {
                if scope == .all {
                    SidebarSectionHeader(
                        title: "Chats",
                        actionSymbol: "plus",
                        actionLabel: "New Chat",
                        onAction: onNewChat
                    )
                    .keyboardShortcut("n", modifiers: .command)
                }
            }
        }

        if scope == .all || scope == .workspacesOnly {
            if scope == .workspacesOnly && !grouping.groupedWorkspaces.isEmpty {
                ForEach(grouping.groupedWorkspaces) { group in
                    Section {
                        workspaceGroupRows(for: group)
                    }
                }
            } else {
                workspacesFlatSection(grouping: grouping)
            }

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
                        .listRowInsets(SidebarLayout.iOSHeaderRowInsets)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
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
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .listRowInsets(SidebarLayout.iOSSessionRowInsets)
            } else {
                ForEach(grouping.groupedWorkspaces) { group in
                    workspaceGroupRows(for: group)
                }
            }
        } header: {
            if scope == .all {
                SidebarSectionHeader(
                    title: "Workspaces",
                    actionSymbol: grouping.groupedWorkspaces.isEmpty ? nil : "folder.badge.plus",
                    actionLabel: "Add Workspace",
                    onAction: grouping.groupedWorkspaces.isEmpty ? nil : { onAddWorkspace(effectiveHostFilter) }
                )
            }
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
        .listRowInsets(SidebarLayout.iOSHeaderRowInsets)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        if expandedBinding.wrappedValue {
            childSessionRows(sessions: group.sessions)
            if group.sessions.isEmpty {
                let isHostOnline = manager.hostStates[group.workspace.hostId]?.isConnected == true
                Button {
                    onNewWorkspaceSession(group.workspace)
                } label: {
                    Text("New Conversation")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, SidebarLayout.workspaceTitleLeadingIndent)
                .disabled(!isHostOnline)
                .listRowInsets(SidebarLayout.iOSSessionRowInsets)
            }
        }
    }

    @ViewBuilder
    private func childSessionRows(sessions: [ScopedSession]) -> some View {
        ForEach(sessions) { item in
            let hostOnline = manager.hostStates[item.hostId]?.isConnected == true
            Group {
                if usesNativeSelection {
                    SessionListRow(
                        manager: manager,
                        item: item,
                        leadingIndent: SidebarLayout.workspaceTitleLeadingIndent
                    )
                    .tag(item.id)
                } else {
                    Button {
                        selection = item.id
                    } label: {
                        SessionListRow(
                            manager: manager,
                            item: item,
                            leadingIndent: SidebarLayout.workspaceTitleLeadingIndent
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .modifier(
                SessionItemActionsModifier(
                    item: item,
                    isHostOnline: hostOnline,
                    onRename: onRenameSession,
                    onDelete: onDeleteSession
                )
            )
            .listRowInsets(SidebarLayout.iOSChildSessionRowInsets)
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
        } else if let proj = grouping.discoveredProjects.first(where: {
            $0.sessions.contains(where: { $0.id == item.id })
        }) {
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
    }
}

private struct SidebarSectionHeader: View {
    let title: String
    var actionSymbol: String? = nil
    var actionLabel: String = ""
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if let actionSymbol, let onAction {
                SectionHeaderButton(
                    symbol: actionSymbol,
                    label: actionLabel,
                    action: onAction
                )
            }
        }
        .padding(.top, 2)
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
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct SidebarRowActionButton: View {
    let symbol: String
    let label: String
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 30)
                .foregroundStyle(.primary.opacity(isDisabled ? 0.35 : 0.78))
                .background(Color.primary.opacity(0.08), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .opacity(isDisabled ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(label)
    }
}

private struct AttentionShortcutRow: View {
    let item: ScopedSession

    var body: some View {
        let needsApproval = item.summary.runState == .waitingApproval || item.summary.pendingApprovalCount > 0
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.summary.title)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(needsApproval ? "Approval needed" : "Running")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(needsApproval ? Color.orange : Color.blue)
                    .lineLimit(1)
            }
            .layoutPriority(1)
            SessionStatusGlyph(summary: item.summary)
        }
        .frame(minHeight: 34)
        .contentShape(Rectangle())
    }
}

private struct SessionListRow: View {
    let manager: MultiHostManager
    let item: ScopedSession
    var showHostSubtitle = false
    var leadingIndent: CGFloat = 0

    private var hostName: String? {
        guard showHostSubtitle else { return nil }
        return manager.host(for: item.hostId)?.displayName
    }

    private var hostState: HostConnectionState {
        manager.hostStates[item.hostId] ?? .disconnected
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.summary.title)
                    .font(.system(size: 15, weight: .regular))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let hostName {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(hostState.statusColor)
                            .frame(width: 6, height: 6)
                        Text(hostName)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .layoutPriority(1)
            if item.summary.runState != .idle || item.summary.pendingApprovalCount > 0 {
                SessionStatusGlyph(summary: item.summary)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, leadingIndent)
        .frame(minHeight: hostName == nil ? 24 : 34)
    }
}

private struct WorkspaceHeaderRow: View {
    let manager: MultiHostManager
    let group: GroupedWorkspace
    @Binding var isExpanded: Bool
    let showHostSubtitle: Bool
    let onNewSession: () -> Void
    let onEditWorkspace: (() -> Void)?
    var onOpenHostWindow: ((String) -> Void)?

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
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.workspace.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isHostOnline ? Color.primary : Color.primary.opacity(0.84))
                            .truncationMode(.middle)
                            .lineLimit(1)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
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
                    }
                    .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            SidebarRowActionButton(
                symbol: "plus",
                label: "New Conversation",
                isDisabled: !isHostOnline,
                action: onNewSession
            )
        }
        .contentShape(Rectangle())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete", role: .destructive) {
                try? manager.deleteWorkspace(id: group.workspace.id)
            }
            if let onEditWorkspace {
                Button("Edit", action: onEditWorkspace)
                    .tint(.accentColor)
            }
        }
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
    let manager: MultiHostManager
    let project: DiscoveredProject
    let title: String
    @Binding var isExpanded: Bool
    let showHostSubtitle: Bool
    let onPin: () -> Void
    let onPinAndEdit: () -> Void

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
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 15.5, weight: .semibold))
                            .lineLimit(nil)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if showHostSubtitle, let host {
                            Text(host.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                SidebarRowActionButton(
                    symbol: "pencil",
                    label: "Pin and Edit Workspace",
                    action: onPinAndEdit
                )
            }
        }
        .contentShape(Rectangle())
        .swipeActions(edge: .trailing) {
            Button("Edit", action: onPinAndEdit)
                .tint(.accentColor)
            Button("Pin", action: onPin)
                .tint(.secondary)
        }
        .contextMenu {
            Button("Pin & Edit Workspace...", action: onPinAndEdit)
            Button("Pin to Workspaces", action: onPin)
            Button("Copy Project Path") {
                PlatformClipboard.copy(project.path)
            }
        }
    }
}
#endif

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
