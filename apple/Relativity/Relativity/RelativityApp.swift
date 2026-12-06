import RelativityCore
import SwiftUI

@main
struct RelativityApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var manager: MultiHostManager

    init() {
        #if os(macOS)
        let label = Host.current().localizedName ?? "macOS"
        #elseif os(iOS)
        let label = UIDevice.current.name
        #else
        let label = "Apple"
        #endif
        _manager = State(initialValue: MultiHostManager(clientLabel: label))
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup("Relativity", id: "overview") {
            OverviewWorkspaceView(manager: manager, fixedHostId: nil)
                .task { await manager.startAll() }
                .onOpenURL { url in
                    Task { _ = try? await manager.pair(uriString: url.absoluteString) }
                }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Quick Switcher") {
                    NotificationCenter.default.post(name: .relativityQuickSwitch, object: nil)
                }
                .keyboardShortcut("k", modifiers: .command)
            }
        }

        WindowGroup("Host", id: "host", for: String.self) { $hostId in
            if let hostId {
                OverviewWorkspaceView(manager: manager, fixedHostId: hostId)
            } else {
                ContentUnavailableView("Select a Host", systemImage: "server.rack")
            }
        }

        MenuBarExtra {
            MenuBarContentView(manager: manager)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: manager.pendingApprovals.isEmpty ? "circle.circle.fill" : "hand.raised.fill")
                if !manager.pendingApprovals.isEmpty {
                    Text("\(manager.pendingApprovals.count)")
                }
            }
        }
        #else
        WindowGroup {
            AdaptiveMobileRootView(manager: manager)
                .task { await manager.startAll() }
                .onOpenURL { url in
                    Task { _ = try? await manager.pair(uriString: url.absoluteString) }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            Task {
                switch phase {
                case .active:
                    await manager.handleEnterForeground()
                case .background:
                    await manager.handleEnterBackground()
                default:
                    break
                }
            }
        }
        #endif
    }
}

extension Notification.Name {
    static let relativityQuickSwitch = Notification.Name("relativityQuickSwitch")
}

private enum ActiveModal: Identifiable {
    case newChat
    case newWorkspaceSession(WorkspaceRecord)
    case addWorkspace
    case pairHost
    case hostsManager
    case quickSwitcher
    case approvalDetail(ScopedApproval)

    var id: String {
        switch self {
        case .newChat: return "newChat"
        case .newWorkspaceSession(let ws): return "newWs:\(ws.id)"
        case .addWorkspace: return "addWs"
        case .pairHost: return "pairHost"
        case .hostsManager: return "hosts"
        case .quickSwitcher: return "quick"
        case .approvalDetail(let ap): return "ap:\(ap.id.hostId):\(ap.id.approvalId)"
        }
    }
}

struct OverviewWorkspaceView: View {
    let manager: MultiHostManager
    let fixedHostId: String?

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var selectedSession: ScopedSessionID?
    @State private var selectedHostFilterId: String? = nil
    @State private var showDiffInspector = false
    @State private var activeModal: ActiveModal?

    private var windowTitle: String {
        if let fixedHostId, let host = manager.host(for: fixedHostId) {
            return host.displayName
        }
        return "Relativity"
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(
                manager: manager,
                selection: $selectedSession,
                fixedHostId: fixedHostId,
                externalHostFilterId: fixedHostId == nil ? $selectedHostFilterId : nil,
                onNewChat: { activeModal = .newChat },
                onNewWorkspaceSession: { ws in activeModal = .newWorkspaceSession(ws) },
                onAddWorkspace: { activeModal = .addWorkspace },
                onOpenHostWindow: openHostWindowAction
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 265, max: 360)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Divider()
                    if manager.hosts.isEmpty {
                        Button {
                            activeModal = .pairHost
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text("Add Host")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        let activeHost = selectedHostFilterId.flatMap { id in manager.hosts.first(where: { $0.id == id }) }
                        let onlineCount = manager.onlineHostIds.count
                        let activeOnline = activeHost.map { manager.hostStates[$0.id]?.isConnected == true } ?? (onlineCount > 0)

                        Menu {
                            Button {
                                selectedHostFilterId = nil
                            } label: {
                                HStack {
                                    Text("All Hosts")
                                    if selectedHostFilterId == nil {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }

                            ForEach(manager.hosts) { host in
                                let isOnline = manager.hostStates[host.id]?.isConnected == true
                                Button {
                                    selectedHostFilterId = host.id
                                } label: {
                                    HStack {
                                        Text("\(host.displayName)\(isOnline ? "" : " (Offline)")")
                                        if selectedHostFilterId == host.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }

                            Divider()

                            Button {
                                activeModal = .pairHost
                            } label: {
                                Label("Add Host...", systemImage: "plus.circle")
                            }

                            Button {
                                activeModal = .hostsManager
                            } label: {
                                Label("Manage Hosts...", systemImage: "server.rack")
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(activeOnline ? Color.green : Color.gray)
                                    .frame(width: 7, height: 7)
                                Text(activeHost?.displayName ?? "All Hosts")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(onlineCount)/\(manager.hosts.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                    }
                }
                .background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        activeModal = .quickSwitcher
                    } label: {
                        Label("Quick Switcher", systemImage: "magnifyingglass")
                    }
                    .help("Quick Switcher (Cmd+K)")
                }
            }
        } detail: {
            if let selectedSession {
                ConversationCanvasView(
                    manager: manager,
                    scopedId: selectedSession,
                    onToggleDiff: { showDiffInspector.toggle() }
                )
            } else if manager.hosts.isEmpty {
                ContentUnavailableView {
                    Label("Welcome to Relativity", systemImage: "circle.circle")
                } description: {
                    Text("Pair a macOS or Linux host running `relativityd` over Tailscale to get started.")
                } actions: {
                    Button("Pair Host") {
                        activeModal = .hostsManager
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView(
                    "Select a Conversation",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Choose a chat or workspace conversation from the sidebar, or press Cmd+K.")
                )
            }
        }
        .navigationTitle(windowTitle)
        .inspector(isPresented: $showDiffInspector) {
            if let selectedSession,
               let summary = manager.sessionSummary(for: selectedSession) {
                DiffInspectorView(
                    manager: manager,
                    scopedSessionId: selectedSession,
                    cwd: summary.cwd
                )
                .inspectorColumnWidth(min: 300, ideal: 380, max: 540)
            } else {
                ContentUnavailableView("No Diff", systemImage: "doc.text")
            }
        }
        .overlay(alignment: .top) {
            if let topApproval = manager.pendingApprovals.first {
                GlobalApprovalBanner(manager: manager, approval: topApproval) {
                    activeModal = .approvalDetail(topApproval)
                }
                .padding()
                .frame(maxWidth: 680)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .relativityQuickSwitch)) { _ in
            activeModal = .quickSwitcher
        }
        .sheet(item: $activeModal) { modal in
            switch modal {
            case .newChat:
                NewSessionSheet(manager: manager, initialKind: .chat) { created in
                    selectedSession = created
                }
            case .newWorkspaceSession(let ws):
                NewSessionSheet(manager: manager, preselectedWorkspace: ws) { created in
                    selectedSession = created
                }
            case .addWorkspace:
                AddWorkspaceSheet(manager: manager)
            case .pairHost:
                PairHostSheet(manager: manager)
            case .hostsManager:
                NavigationStack {
                    HostsListView(manager: manager, onOpenHostWindow: openHostWindowAction)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { activeModal = nil }
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 520, minHeight: 420)
                #endif
            case .quickSwitcher:
                QuickSwitcherSheet(
                    manager: manager,
                    onSelectSession: { sid in selectedSession = sid },
                    onOpenHost: openHostWindowAction
                )
            case .approvalDetail(let approval):
                ApprovalDetailSheet(manager: manager, approval: approval)
            }
        }
    }

    private var openHostWindowAction: ((String) -> Void)? {
        #if os(macOS)
        return { hostId in
            openWindow(id: "host", value: hostId)
        }
        #else
        return nil
        #endif
    }
}

#if os(macOS)
private struct MenuBarContentView: View {
    let manager: MultiHostManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let onlineCount = manager.onlineHostIds.count
        Text("Hosts Online: \(onlineCount) / \(manager.hosts.count)")
            .font(.caption)

        if !manager.pendingApprovals.isEmpty {
            Divider()
            Text("Pending Approvals (\(manager.pendingApprovals.count))")
                .font(.caption.weight(.semibold))
            ForEach(manager.pendingApprovals.prefix(5)) { ap in
                Button("Allow \(ap.toolName) on \(manager.host(for: ap.hostId)?.displayName ?? ap.hostId)") {
                    Task { _ = try? await manager.respondToApproval(ap, optionId: "allow") }
                }
            }
        }

        Divider()
        ForEach(manager.hosts) { host in
            Button("Open \(host.displayName)") {
                openWindow(id: "host", value: host.id)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        Button("Open All-Hosts Workspace") {
            openWindow(id: "overview")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit Relativity") {
            NSApp.terminate(nil)
        }
    }
}
#endif

#if os(iOS)
struct AdaptiveMobileRootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let manager: MultiHostManager

    @State private var selectedTab: MobileTab = .workspace
    @State private var selectedWorkspaceSession: ScopedSessionID?
    @State private var selectedChatSession: ScopedSessionID?
    @State private var showDiffSheet = false
    @State private var activeModal: ActiveModal?

    enum MobileTab {
        case workspace
        case chat
        case hosts
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                OverviewWorkspaceView(manager: manager, fixedHostId: nil)
            } else {
                TabView(selection: $selectedTab) {
                    NavigationStack {
                        SidebarView(
                            manager: manager,
                            selection: $selectedWorkspaceSession,
                            scope: .workspacesOnly,
                            onNewChat: { activeModal = .newChat },
                            onNewWorkspaceSession: { ws in activeModal = .newWorkspaceSession(ws) },
                            onAddWorkspace: { activeModal = .addWorkspace }
                        )
                        .navigationTitle("Workspace")
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button {
                                    activeModal = .addWorkspace
                                } label: {
                                    Image(systemName: "folder.badge.plus")
                                }
                            }
                        }
                        .navigationDestination(item: $selectedWorkspaceSession) { sid in
                            conversationDestination(for: sid)
                        }
                    }
                    .tabItem {
                        Label("Workspace", systemImage: "square.stack.3d.up.fill")
                    }
                    .tag(MobileTab.workspace)

                    NavigationStack {
                        SidebarView(
                            manager: manager,
                            selection: $selectedChatSession,
                            scope: .chatsOnly,
                            onNewChat: { activeModal = .newChat },
                            onNewWorkspaceSession: { ws in activeModal = .newWorkspaceSession(ws) },
                            onAddWorkspace: { activeModal = .addWorkspace }
                        )
                        .navigationTitle("Chat")
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button {
                                    activeModal = .newChat
                                } label: {
                                    Image(systemName: "square.and.pencil")
                                }
                            }
                        }
                        .navigationDestination(item: $selectedChatSession) { sid in
                            conversationDestination(for: sid)
                        }
                    }
                    .tabItem {
                        Label("Chat", systemImage: "bubble.left.and.bubble.right.fill")
                    }
                    .tag(MobileTab.chat)

                    NavigationStack {
                        HostsListView(manager: manager)
                    }
                    .tabItem {
                        Label("Hosts", systemImage: "server.rack")
                    }
                    .tag(MobileTab.hosts)
                }
                .overlay(alignment: .top) {
                    if let topApproval = manager.pendingApprovals.first {
                        GlobalApprovalBanner(manager: manager, approval: topApproval) {
                            activeModal = .approvalDetail(topApproval)
                        }
                        .padding(.horizontal)
                        .padding(.top, 4)
                    }
                }
                .sheet(item: $activeModal) { modal in
                    switch modal {
                    case .newChat:
                        NewSessionSheet(manager: manager, initialKind: .chat) { created in
                            selectedTab = .chat
                            selectedChatSession = created
                        }
                    case .newWorkspaceSession(let ws):
                        NewSessionSheet(manager: manager, preselectedWorkspace: ws) { created in
                            selectedTab = .workspace
                            selectedWorkspaceSession = created
                        }
                    case .addWorkspace:
                        AddWorkspaceSheet(manager: manager)
                    case .approvalDetail(let approval):
                        ApprovalDetailSheet(manager: manager, approval: approval)
                    case .hostsManager, .quickSwitcher:
                        EmptyView()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func conversationDestination(for sid: ScopedSessionID) -> some View {
        ConversationCanvasView(
            manager: manager,
            scopedId: sid,
            onToggleDiff: { showDiffSheet = true }
        )
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showDiffSheet) {
            if let summary = manager.sessionSummary(for: sid) {
                NavigationStack {
                    DiffInspectorView(
                        manager: manager,
                        scopedSessionId: sid,
                        cwd: summary.cwd
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showDiffSheet = false }
                        }
                    }
                }
            }
        }
    }
}
#endif
