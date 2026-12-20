import RelativityCore
import SwiftUI

enum SidebarLayout {
    static let capsuleInset: CGFloat = 10
    // Match the native sidebar row inset inside the two glass capsules.
    static let capsulePadding: CGFloat = 16 - capsuleInset
    static let statusWidth: CGFloat = 16
    static let workspaceIconSize: CGFloat = 22
    static let workspaceIconSpacing: CGFloat = 8
    static var workspaceTitleLeadingIndent: CGFloat { workspaceIconSize + workspaceIconSpacing }
}

// A session can be visible in several sections, but only one row owns selection.
private enum SidebarSource: Hashable {
    case approval, pinned, recent, chats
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

struct HarnessIcon: View {
    let id: String

    var body: some View {
        switch id {
        case "codex":
            Image("Codex").resizable().scaledToFit()
        case "agy":
            Canvas { context, size in
                context.scaleBy(x: size.width / 24, y: size.height / 24)
                var path = Path()
                path.move(to: .init(x: 0.7, y: 20))
                path.addCurve(
                    to: .init(x: 12, y: 3), control1: .init(x: 5.6, y: 18), control2: .init(x: 7.2, y: 3))
                path.addCurve(
                    to: .init(x: 23.3, y: 20), control1: .init(x: 16.8, y: 3), control2: .init(x: 18.4, y: 18))
                path.addCurve(
                    to: .init(x: 13.2, y: 11.7), control1: .init(x: 18.4, y: 21), control2: .init(x: 15.5, y: 15.3))
                path.addQuadCurve(to: .init(x: 10.8, y: 11.7), control: .init(x: 12, y: 9.7))
                path.addCurve(
                    to: .init(x: 0.7, y: 20), control1: .init(x: 8.5, y: 15.3), control2: .init(x: 5.6, y: 21))
                context.fill(path, with: .foreground)
            }
        case "claude":
            Canvas { context, size in
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.scaleBy(x: size.width / 24, y: size.height / 24)
                context.rotate(by: .degrees(9))
                for index in 0..<6 {
                    let length: CGFloat = index.isMultiple(of: 3) ? 21 : 19
                    let ray = CGRect(x: -1.3, y: -length / 2, width: 2.6, height: length)
                    context.fill(Path(roundedRect: ray, cornerRadius: 1.3), with: .foreground)
                    context.rotate(by: .degrees(30))
                }
            }
        default:
            Image(systemName: "bubble.left").resizable().scaledToFit()
        }
    }
}

#if os(macOS)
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
#endif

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
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("relativity.sidebar.pinned") private var pinnedData = Data()
    @AppStorage("relativity.sidebar.showPinned") private var showPinned = true
    @AppStorage("relativity.sidebar.showRecent") private var showRecent = true
    @AppStorage("relativity.sidebar.showProjects") private var showProjects = true
    @AppStorage("relativity.sidebar.showChats") private var showChats = true
    @State private var pins: [ScopedSessionID] = []
    @State private var expanded: Set<String> = []
    @State private var showAllRecent = false
    @State private var search = ""
    @State private var clickedRow: SidebarSelection?
    @State private var sidebarError: String?
    #if os(macOS)
    @State private var hoveredProject: String?

    private var sidebarFont: Font { .system(size: 13 * scale) }
    // Leave the native sidebar its vertical row padding.
    private var rowHeight: CGFloat { max(20, ceil(17 * scale) + 3) }
    private let recentLimit = 6
    private var headerHeight: CGFloat { rowHeight + 9 }
    private let actionSize: CGFloat = 28
    private let highlightInset: CGFloat = -3
    #else
    @ScaledMetric private var scaledHeight: CGFloat = 46
    private var rowHeight: CGFloat { max(44, scaledHeight) }
    private var sidebarFont: Font { .body }
    private let recentLimit = 4
    private var headerHeight: CGFloat { rowHeight }
    private let actionSize: CGFloat = 44
    private let highlightInset: CGFloat = 2
    #endif
    private var hostID: String? { fixedHostId ?? externalHostFilterId?.wrappedValue }
    private var searching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        let host = hostID
        let sections = MacSidebarSections(
            sessions: manager.allScopedSessions.filter { host == nil || $0.hostId == host },
            pinnedIDs: pins,
            workspaces: manager.workspaces.filter { host == nil || $0.hostId == host },
            approvalIDs: Set(
                manager.pendingApprovals.map { ScopedSessionID(hostId: $0.hostId, sessionId: $0.sessionId) }),
            query: search, hosts: manager.hosts)
        let recent = sections.recent.prefix(showAllRecent || searching ? sections.recent.count : recentLimit)
        let active = selectedRow(in: sections, recent: recent)
        #if os(macOS)
        let rowSelection = Binding<SidebarSelection?>(
            get: { active },
            set: { row in
                // Filtering or collapsing the list must not close the open conversation.
                guard let row else { return }
                clickedRow = row
                selection = row.session
            })

        #else
        let rowSelection: Binding<SidebarSelection?>? = nil
        #endif
        List(selection: rowSelection) {
            Group {
                rows(sections, recent: recent, active: active)
            }
            #if os(iOS)
            .listRowInsets(EdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 18))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            #endif
        }
        #if os(iOS)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        #else
        .listStyle(.sidebar)
        #endif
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

    @ViewBuilder
    private func rows(
        _ sections: MacSidebarSections, recent: ArraySlice<ScopedSession>, active: SidebarSelection?
    ) -> some View {
        if !sections.approvals.isEmpty {
            Text("Needs approval")
                .font(sidebarFont)
                .foregroundStyle(.primary.opacity(0.7))
                .selectionDisabled()
            conversations(sections.approvals, source: .approval, active: active)
        }
        sectionHeader("Pinned", isOpen: $showPinned)
            #if os(macOS)
        .background { SidebarHighlightStyle().allowsHitTesting(false) }
            #endif
        if showPinned || searching {
            conversations(sections.pinned, source: .pinned, active: active)
        }

        HStack(spacing: 0) {
            sectionHeader("Recent", isOpen: $showRecent)
            if !searching && showRecent && sections.recent.count > recentLimit {
                Button {
                    showAllRecent.toggle()
                } label: {
                    Image(systemName: showAllRecent ? "chevron.up" : "ellipsis")
                        .frame(width: actionSize, height: actionSize)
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
                    .frame(width: actionSize, height: actionSize)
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

        HStack(spacing: 0) {
            sectionHeader("Chats", isOpen: $showChats)
            #if os(iOS)
            Button(action: onNewChat) {
                Image(systemName: "plus")
                    .frame(width: actionSize, height: actionSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("New Chat")
            #endif
        }
        .selectionDisabled()
        if showChats || searching {
            conversations(sections.projects.chatSessions, source: .chats, active: active)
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
            for group in sections.projects.groupedWorkspaces where searching || expanded.contains(group.id) {
                if group.sessions.contains(where: { $0.id == selection }) { locations.append(.project(group.id)) }
            }
            for project in sections.projects.discoveredProjects where searching || expanded.contains(project.id) {
                if project.sessions.contains(where: { $0.id == selection }) { locations.append(.project(project.id)) }
            }
        }
        if (showChats || searching) && sections.projects.chatSessions.contains(where: { $0.id == selection }) {
            locations.append(.chats)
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
            #if os(macOS)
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
            #endif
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
            .frame(maxWidth: .infinity, minHeight: headerHeight, alignment: .leading)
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

    private func iconColor(_ host: HostProfile?) -> Color {
        guard let host else { return .secondary }
        let color: Color =
            switch (colorScheme, host.accentColor) {
            case (.light, .blue): Color(red: 0, green: 0.43, blue: 0.75)
            case (.light, .purple): Color(red: 0.56, green: 0.27, blue: 0.78)
            case (.dark, .blue): Color(red: 0.40, green: 0.74, blue: 1)
            case (.dark, .purple): Color(red: 0.80, green: 0.60, blue: 1)
            case (.dark, .indigo): Color(red: 0.62, green: 0.60, blue: 1)
            default: host.accentColor.swiftUIColor
            }
        return color.opacity(manager.hostStates[host.id]?.isConnected == true ? 1 : 0.55)
    }

    private func conversation(_ row: SidebarRow, selected: Bool) -> some View {
        let item = row.item
        let approval = row.source == .approval
        let pinned = pins.contains(item.id)
        let online = manager.hostStates[item.hostId]?.isConnected == true
        let host = manager.host(for: item.hostId)
        let harnessID = item.summary.harnessId
        let harnesses = manager.hostInfos[item.hostId]?.harnesses
        let harness = harnesses?.first { $0.id == harnessID }?.name ?? harnessID
        let origin = "\(harness) · \(host?.displayName ?? item.hostId)"
        #if os(macOS)
        let size = min(17 * scale, SidebarLayout.workspaceIconSize)
        #else
        let size = SidebarLayout.workspaceIconSize
        #endif
        let label = HStack(spacing: SidebarLayout.workspaceIconSpacing) {
            HarnessIcon(id: harnessID)
                .foregroundStyle(iconColor(host))
                .frame(width: size, height: size)
                .frame(width: SidebarLayout.workspaceIconSize)
                .accessibilityLabel(origin)
            Text(item.summary.title)
                .font(sidebarFont)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if approval || item.summary.runState != .idle || item.summary.pendingApprovalCount > 0 {
                SessionStatusGlyph(summary: item.summary, needsApproval: approval)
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
                    .padding(.vertical, highlightInset)
                    .padding(.horizontal, -6)
            }
        }
        .contentShape(Rectangle())
        .help("\(item.summary.title)\n\(origin)")

        return Group {
            #if os(macOS)
            label.tag(row.id)
            #else
            Button {
                clickedRow = row.id
                selection = item.id
            } label: {
                label
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .leading) {
                Button(pinned ? "Unpin" : "Pin") { togglePin(item.id) }
                    .tint(.orange)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if let onDeleteSession {
                    Button("Delete", role: .destructive) { onDeleteSession(item) }.disabled(!online)
                }
                if let onRenameSession {
                    Button("Rename") { onRenameSession(item) }.tint(.accentColor).disabled(!online)
                }
            }
            #endif
        }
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
        ForEach(groups.groupedWorkspaces) { group in
            let workspace = group.workspace
            let online = manager.hostStates[workspace.hostId]?.isConnected == true
            projectHeader(
                id: group.id, title: workspace.displayName, hostID: workspace.hostId,
                symbol: workspace.icon,
                path: workspace.primaryPath,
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
            #if os(iOS)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Delete", role: .destructive) {
                    do { try manager.deleteWorkspace(id: group.id) } catch { sidebarError = error.localizedDescription }
                }
                if let onEditWorkspace {
                    Button("Edit") { onEditWorkspace(workspace) }.tint(.accentColor)
                }
            }
            #endif
            if searching || expanded.contains(group.id) {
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
            projectHeader(
                id: project.id, title: project.displayName, hostID: project.hostId,
                symbol: "folder.fill", path: nil
            )
            .contextMenu {
                if let onOpenHostWindow { Button("Open Host Window") { onOpenHostWindow(project.hostId) } }
            }
            if searching || expanded.contains(project.id) {
                conversations(project.sessions, source: .project(project.id), active: active)
            }
        }
    }

    private func projectHeader(
        id: String, title: String, hostID: String, symbol: String,
        path: String?, enabled: Bool = true, action: (() -> Void)? = nil
    ) -> some View {
        let open = searching || expanded.contains(id)
        let host = manager.host(for: hostID)
        let tooltip = [title, host?.displayName, path].compactMap { $0 }.joined(separator: "\n")
        #if os(macOS)
        let hovered = hoveredProject == id
        #endif
        return Button {
            if open { expanded.remove(id) } else { expanded.insert(id) }
        } label: {
            HStack(spacing: SidebarLayout.workspaceIconSpacing) {
                Image(systemName: symbol)
                    .font(.system(size: 17))
                    .foregroundStyle(iconColor(host))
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
                    #if os(macOS)
                .padding(.leading, 22)
                    #else
                .padding(.leading, action == nil ? 0 : 44)
                    #endif
            }
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(searching)
        .help(tooltip)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .overlay(alignment: .trailing) {
            if let action {
                Button(action: action) {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: actionSize, height: actionSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 17)
                .help("New Conversation")
                .accessibilityLabel("New Conversation")
                .disabled(!enabled)
                #if os(macOS)
                .opacity(hovered ? 1 : 0)
                .allowsHitTesting(hovered)
                #endif
            }
        }
        #if os(macOS)
        .onHover { inside in
            if inside { hoveredProject = id } else if hoveredProject == id { hoveredProject = nil }
        }
        #endif
        .selectionDisabled()
    }
}
private struct SessionStatusGlyph: View {
    let summary: SessionSummary
    var needsApproval = false

    var body: some View {
        if needsApproval || summary.pendingApprovalCount > 0 || summary.runState == .waitingApproval {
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
