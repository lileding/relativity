import RelativityCore
import SwiftUI

@main
struct RelativityApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var manager: MultiHostManager
    #if os(macOS)
    @State private var workspace: WorkspaceActions?
    @AppStorage(RelativityFontScale.storageKey) private var macFontScale: Double = RelativityFontScale.defaultScale
    #endif

    private static var previewSession: Bool {
        #if DEBUG && (os(macOS) || (os(iOS) && targetEnvironment(simulator)))
        ProcessInfo.processInfo.arguments.contains("-relativity-preview")
        #else
        false
        #endif
    }

    init() {
        #if os(macOS)
        let label = Host.current().localizedName ?? "macOS"
        #elseif os(iOS)
        let label = UIDevice.current.name
        #else
        let label = "Apple"
        #endif
        #if DEBUG
        if Self.previewSession {
            _manager = State(initialValue: MultiHostManager.preview())
            return
        }
        #endif
        _manager = State(initialValue: MultiHostManager(clientLabel: label))
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup("Relativity", id: "overview") {
            OverviewWorkspaceView(
                manager: manager, fixedHostId: nil,
                initialSession: Self.previewSession ? manager.activeSessionId : nil
            )
            .environment(\.relativityFontScale, CGFloat(RelativityFontScale.clamped(macFontScale)))
            .environment(\.activeWorkspace, $workspace)
            .task { if !Self.previewSession { await manager.startAll() } }
            .onOpenURL { url in
                guard !Self.previewSession else { return }
                Task { _ = try? await manager.pair(uriString: url.absoluteString) }
            }
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            WorkspaceCommands(workspace: $workspace)
            CommandGroup(after: .toolbar) {
                Button("Zoom In") {
                    macFontScale = RelativityFontScale.zoomIn(macFontScale)
                }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(RelativityFontScale.clamped(macFontScale) >= RelativityFontScale.maxScale)

                Button("Zoom Out") {
                    macFontScale = RelativityFontScale.zoomOut(macFontScale)
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(RelativityFontScale.clamped(macFontScale) <= RelativityFontScale.minScale)

                Button("Actual Size") {
                    macFontScale = RelativityFontScale.defaultScale
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(RelativityFontScale.isDefault(macFontScale))
            }
        }

        WindowGroup("Host", id: "host", for: String.self) { $hostId in
            if let hostId {
                OverviewWorkspaceView(manager: manager, fixedHostId: hostId)
                    .environment(\.relativityFontScale, CGFloat(RelativityFontScale.clamped(macFontScale)))
                    .environment(\.activeWorkspace, $workspace)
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
                .task { if !Self.previewSession { await manager.startAll() } }
                .onOpenURL { url in
                    guard !Self.previewSession else { return }
                    Task { _ = try? await manager.pair(uriString: url.absoluteString) }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            guard !Self.previewSession else { return }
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

#if os(macOS)
private struct WorkspaceActions {
    let id: UUID
    let modal: Binding<ActiveModal?>
    let inspector: Binding<Bool>?
}

extension EnvironmentValues {
    @Entry fileprivate var activeWorkspace: Binding<WorkspaceActions?> = .constant(nil)
}

private struct WorkspaceCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    // Resolve the target when the command runs. The menu can be built before a window becomes active.
    @Binding var workspace: WorkspaceActions?

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Global Chat") {
                workspace?.modal.wrappedValue = .newChat
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("New Window") {
                openWindow(id: "overview")
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("Quick Switcher") {
                workspace?.modal.wrappedValue = .quickSwitcher
            }
            .keyboardShortcut("k", modifiers: .command)
        }
        CommandGroup(after: .toolbar) {
            Button("Toggle Diff Inspector") {
                workspace?.inspector?.wrappedValue.toggle()
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(workspace != nil && workspace?.inspector == nil)
            Divider()
        }
    }
}
#endif

private enum ActiveModal: Identifiable {
    case newChat
    case newWorkspaceSession(WorkspaceRecord)
    case addWorkspace(preferredHostId: String?)
    case editWorkspace(WorkspaceRecord)
    case pairHost
    case hostsManager
    case quickSwitcher
    case approvalDetail(ScopedApproval)

    var id: String {
        switch self {
        case .newChat: return "newChat"
        case .newWorkspaceSession(let ws): return "newWs:\(ws.id)"
        case .addWorkspace(let hostId): return "addWs:\(hostId ?? "any")"
        case .editWorkspace(let ws): return "editWs:\(ws.id)"
        case .pairHost: return "pairHost"
        case .hostsManager: return "hosts"
        case .quickSwitcher: return "quick"
        case .approvalDetail(let ap): return "ap:\(ap.id.hostId):\(ap.id.approvalId)"
        }
    }
}

private struct PairingWelcomeView: View {
    let pair: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Welcome to Relativity", systemImage: "circle.circle")
        } description: {
            Text("Pair a macOS or Linux host running `relativityd` over Tailscale to get started.")
        } actions: {
            Button("Pair Host", action: pair)
                .relativityGlassButton(prominent: true)
        }
    }
}

struct OverviewWorkspaceView: View {
    let manager: MultiHostManager
    let fixedHostId: String?

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.relativityFontScale) private var sidebarScale
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.activeWorkspace) private var activeWorkspace
    @State private var windowID = UUID()
    @FocusState private var emptyDetailFocused: Bool
    #endif

    private let onSelectionChange: ((ScopedSessionID?) -> Void)?
    @State private var selectedSession: ScopedSessionID?
    @State private var selectedHostFilterId: String? = nil
    @State private var showDiffInspector = false
    @State private var activeModal: ActiveModal?
    @State private var renamingSession: ScopedSession?
    @State private var deletingSession: ScopedSession?

    init(manager: MultiHostManager, fixedHostId: String?, initialSession: ScopedSessionID? = nil,
         onSelectionChange: ((ScopedSessionID?) -> Void)? = nil) {
        self.onSelectionChange = onSelectionChange
        self.manager = manager
        self.fixedHostId = fixedHostId
        _selectedSession = State(initialValue: initialSession)
    }

    #if os(macOS)
    private func clearWorkspaceActions() {
        if activeWorkspace.wrappedValue?.id == windowID {
            activeWorkspace.wrappedValue = nil
        }
    }
    #endif

    private var isWorkspaceSession: Bool {
        selectedSession.flatMap { manager.sessionSummary(for: $0) }?.sessionKind == .workspace
    }

    private var inspectorPresentation: Binding<Bool> {
        // Only explicit actions may open the inspector, including in restored windows.
        Binding(
            get: { showDiffInspector },
            set: { visible in
                if !visible { showDiffInspector = false }
            }
        )
    }

    private var windowTitle: String {
        if let fixedHostId, let host = manager.host(for: fixedHostId) {
            return host.displayName
        }
        return "Relativity"
    }

    private var detailBackgroundColor: Color {
        #if os(macOS)
        return Color(nsColor: .windowBackgroundColor)
        #else
        return Color(uiColor: .systemBackground)
        #endif
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                SidebarView(
                    manager: manager,
                    selection: $selectedSession,
                    fixedHostId: fixedHostId,
                    externalHostFilterId: fixedHostId == nil ? $selectedHostFilterId : nil,
                    onNewChat: { activeModal = .newChat },
                    onNewWorkspaceSession: { ws in activeModal = .newWorkspaceSession(ws) },
                    onAddWorkspace: { preferred in activeModal = .addWorkspace(preferredHostId: preferred) },
                    onEditWorkspace: { ws in activeModal = .editWorkspace(ws) },
                    onRenameSession: { sess in renamingSession = sess },
                    onDeleteSession: { sess in deletingSession = sess },
                    onOpenHostWindow: openHostWindowAction
                )
                sidebarHostFooter
            }
            .navigationSplitViewColumnWidth(
                min: RelativityLayout.sidebarMinWidth,
                ideal: RelativityLayout.sidebarIdealWidth,
                max: RelativityLayout.sidebarMaxWidth
            )
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        activeModal = .quickSwitcher
                    } label: {
                        Label("Quick Switcher", systemImage: "magnifyingglass")
                    }
                    #if os(iOS)
                    .keyboardShortcut("k", modifiers: .command)
                    #endif
                    .help("Quick Switcher (Cmd+K)")
                }
            }
        } detail: {
            if let selectedSession {
                ConversationCanvasView(
                    manager: manager,
                    scopedId: selectedSession,
                    onToggleDiff: { showDiffInspector.toggle() },
                    onRenameSession: {
                        if let sess = manager.allScopedSessions.first(where: { $0.id == selectedSession }) {
                            renamingSession = sess
                        }
                    },
                    onDeleteSession: {
                        if let sess = manager.allScopedSessions.first(where: { $0.id == selectedSession }) {
                            deletingSession = sess
                        }
                    }
                )
                .id(selectedSession)
            } else if manager.hosts.isEmpty {
                PairingWelcomeView { activeModal = .pairHost }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    detailBackgroundColor
                        .ignoresSafeArea()
                        .relativityBackgroundExtension()
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("Select a conversation")
                        .font(.system(size: 17, weight: .semibold))
                    Text("Choose one in the sidebar or press ⌘K.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #if os(macOS)
                .focusable()
                .focusEffectDisabled()
                .focused($emptyDetailFocused)
                .defaultFocus($emptyDetailFocused, true)
                #endif
                .background {
                    detailBackgroundColor
                        .ignoresSafeArea()
                        .relativityBackgroundExtension()
                }
            }
        }
        .relativityFloatingToolbar()
        .navigationTitle(windowTitle)
        .onChange(of: selectedSession) { _, session in
            onSelectionChange?(session)
            if !isWorkspaceSession {
                showDiffInspector = false
            }
        }
        .inspector(isPresented: inspectorPresentation) {
            if showDiffInspector, let selectedSession,
               let summary = manager.sessionSummary(for: selectedSession) {
                DiffInspectorView(
                    manager: manager,
                    scopedSessionId: selectedSession,
                    cwd: summary.cwd
                )
                .id(selectedSession)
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
        #if os(macOS)
        .onChange(of: appearsActive ? isWorkspaceSession : nil, initial: true) { _, available in
            if let available {
                activeWorkspace.wrappedValue = WorkspaceActions(
                    id: windowID, modal: $activeModal, inspector: available ? $showDiffInspector : nil
                )
            } else {
                clearWorkspaceActions()
            }
        }
        .onDisappear(perform: clearWorkspaceActions)
        #endif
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
            case .addWorkspace(let preferredHostId):
                AddWorkspaceSheet(manager: manager, preferredHostId: preferredHostId)
            case .editWorkspace(let ws):
                AddWorkspaceSheet(manager: manager, editingWorkspace: ws)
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
                .frame(minWidth: 540, minHeight: 440)
                #endif
                .relativitySheetSurface(focused: true)
            case .quickSwitcher:
                QuickSwitcherSheet(
                    manager: manager,
                    onSelectSession: { sid in selectedSession = sid },
                    onOpenHost: openHostWindowAction,
                    onSelectWorkspace: { ws in activeModal = .editWorkspace(ws) },
                    onNewChat: { activeModal = .newChat },
                    onAddWorkspace: { activeModal = .addWorkspace(preferredHostId: selectedHostFilterId) },
                    onToggleDiff: {
                        if isWorkspaceSession { showDiffInspector.toggle() }
                    },
                    onManageHosts: { activeModal = .hostsManager }
                )
            case .approvalDetail(let approval):
                ApprovalDetailSheet(manager: manager, approval: approval)
            }
        }
        .onChange(of: manager.allScopedSessions.map(\.id)) { _, validIds in
            if let current = selectedSession, !validIds.contains(current) {
                selectedSession = nil
                showDiffInspector = false
            }
        }
        .modifier(ConversationActionsPresenter(
            manager: manager,
            renamingSession: $renamingSession,
            deletingSession: $deletingSession
        ) { deletedId in
            if selectedSession == deletedId {
                selectedSession = nil
                showDiffInspector = false
            }
        })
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

    @ViewBuilder
    private var sidebarHostFooter: some View {
        let onlineCount = manager.onlineHostIds.count
        let fixedHost = fixedHostId.flatMap { id in manager.hosts.first(where: { $0.id == id }) }
        let selectedHost = selectedHostFilterId.flatMap { id in manager.hosts.first(where: { $0.id == id }) }
        let displayHost = fixedHost ?? selectedHost
        let statusState = displayHost.map { manager.hostStates[$0.id] ?? .disconnected }
        let dotColor: Color = statusState?.statusColor ?? (onlineCount > 0 ? .green : .gray)
        let titleText = displayHost?.displayName ?? "All Hosts"
        let subtitleText = fixedHost != nil ? (statusState?.shortLabel ?? "Offline") : "\(onlineCount)/\(manager.hosts.count)"

        Group {
            if manager.hosts.isEmpty {
                Button {
                    activeModal = .pairHost
                } label: {
                    hostFooterCard(
                        dotColor: nil,
                        symbol: "plus.circle.fill",
                        title: "Add Host",
                        trailing: nil
                    )
                }
                .buttonStyle(.plain)
            } else {
                #if os(macOS)
                MacAnchoredMenuButton(placement: .aboveLeading, items: {
                    hostMenuSpecs(fixedHost: fixedHost)
                }) {
                    hostFooterCard(
                        dotColor: dotColor,
                        symbol: nil,
                        title: titleText,
                        trailing: subtitleText
                    )
                }
                #else
                Menu {
                    if fixedHostId == nil {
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
                            let st = manager.hostStates[host.id] ?? .disconnected
                            Button {
                                selectedHostFilterId = host.id
                            } label: {
                                HStack {
                                    Text("\(host.displayName) — \(st.shortLabel)")
                                    if selectedHostFilterId == host.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }

                        Divider()
                    }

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
                    hostFooterCard(
                        dotColor: dotColor,
                        symbol: nil,
                        title: titleText,
                        trailing: subtitleText
                    )
                }
                .buttonStyle(.plain)
                #endif
            }
        }
        .padding(.horizontal, SidebarLayout.capsuleInset)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func hostFooterCard(
        dotColor: Color?,
        symbol: String?,
        title: String,
        trailing: String?
    ) -> some View {
        HStack(spacing: 8) {
            Group {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                } else if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                }
            }
            #if os(macOS)
            .frame(width: SidebarLayout.workspaceIconSize)
            #endif

            Text(title)
                #if os(macOS)
            .font(.system(size: 13 * sidebarScale))
                #else
            .font(.system(size: 13, weight: .medium))
                #endif
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 6)

            if let trailing {
                Text(trailing)
                    #if os(macOS)
                .font(.system(size: 13 * sidebarScale))
                .monospacedDigit()
                    #else
                .font(.system(size: 11, design: .monospaced))
                    #endif
                    .foregroundStyle(.secondary)
            }

            Image(systemName: symbol != nil ? "chevron.right" : "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                #if os(macOS)
            .frame(width: SidebarLayout.statusWidth)
                #endif
        }
        #if os(macOS)
        .padding(.horizontal, SidebarLayout.capsulePadding)
        #else
        .padding(.horizontal, 12)
        #endif
        .frame(maxWidth: .infinity, minHeight: 36)
        .relativityGlassCapsule(interactive: true)
        .shadow(color: .black.opacity(0.08), radius: 8, x: 0, y: 2)
        .contentShape(Capsule())
    }

    #if os(macOS)
    private func hostMenuSpecs(fixedHost: HostProfile?) -> [MacMenuItemSpec] {
        var specs: [MacMenuItemSpec] = []
        if let fixedHost {
            let st = manager.hostStates[fixedHost.id] ?? .disconnected
            specs.append(.action(
                title: "\(fixedHost.displayName) — \(st.shortLabel)",
                symbol: st.isConnected ? "circle.fill" : "circle",
                isSelected: true,
                isEnabled: false
            ) {})
            specs.append(.separator)
        } else {
            specs.append(.action(
                title: "All Hosts",
                symbol: "server.rack",
                isSelected: selectedHostFilterId == nil
            ) {
                selectedHostFilterId = nil
            })
            for host in manager.hosts {
                let st = manager.hostStates[host.id] ?? .disconnected
                specs.append(.action(
                    title: "\(host.displayName) — \(st.shortLabel)",
                    symbol: st.isConnected ? "circle.fill" : "circle",
                    isSelected: selectedHostFilterId == host.id
                ) {
                    selectedHostFilterId = host.id
                })
            }
            specs.append(.separator)
        }

        specs.append(.action(title: "Add Host...", symbol: "plus.circle") {
            activeModal = .pairHost
        })
        specs.append(.action(title: "Manage Hosts...", symbol: "server.rack") {
            activeModal = .hostsManager
        })
        return specs
    }
    #endif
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

    @State private var drafts = MobileDrafts()
    @State private var selectedTab: MobileTab = .workspace
    @State private var selectedWorkspaceSession: ScopedSessionID?
    @State private var selectedChatSession: ScopedSessionID?
    @State private var selectedSearchSession: ScopedSessionID?
    @State private var searchQuery: String = ""
    @State private var showDiffSheet = false
    @State private var activeModal: ActiveModal?
    @State private var renamingSession: ScopedSession?
    @State private var deletingSession: ScopedSession?

    init(manager: MultiHostManager) {
        self.manager = manager
        if let active = manager.activeSessionId {
            if manager.sessionSummary(for: active)?.sessionKind == .chat {
                _selectedTab = State(initialValue: .chat)
                _selectedChatSession = State(initialValue: active)
            } else {
                _selectedWorkspaceSession = State(initialValue: active)
            }
        }
    }

    enum MobileTab: Hashable {
        case workspace
        case chat
        case hosts
        case search
    }

    private var visibleSession: ScopedSessionID? {
        switch selectedTab {
        case .workspace: return selectedWorkspaceSession
        case .chat: return selectedChatSession
        case .search: return selectedSearchSession
        case .hosts: return nil
        }
    }

    private func selectFromSidebar(_ session: ScopedSessionID?) {
        if let session, manager.sessionSummary(for: session)?.sessionKind == .chat {
            selectedTab = .chat
            selectedChatSession = session
        } else {
            selectedTab = .workspace
            selectedWorkspaceSession = session
        }
    }

    private var activeRunningSession: ScopedSession? {
        manager.allScopedSessions.first(where: {
            $0.summary.runState == .waitingApproval || $0.summary.pendingApprovalCount > 0
        }) ?? manager.allScopedSessions.first(where: { $0.summary.runState == .running })
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                OverviewWorkspaceView(manager: manager, fixedHostId: nil, initialSession: visibleSession,
                                      onSelectionChange: selectFromSidebar)
            } else {
                mobileTabView
                .relativityTabBarMinimizeOnScroll()
                .relativityTabBottomAccessory(isEnabled: visibleSession == nil && !manager.hosts.isEmpty) {
                    if let active = activeRunningSession {
                        mobileActiveSessionAccessory(active)
                    } else if !manager.hosts.isEmpty {
                        mobileClusterStatusAccessory
                    }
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
                    case .addWorkspace(let preferredHostId):
                        AddWorkspaceSheet(manager: manager, preferredHostId: preferredHostId)
                    case .editWorkspace(let ws):
                        AddWorkspaceSheet(manager: manager, editingWorkspace: ws)
                    case .pairHost:
                        PairHostSheet(manager: manager)
                    case .approvalDetail(let approval):
                        ApprovalDetailSheet(manager: manager, approval: approval)
                    case .hostsManager, .quickSwitcher:
                        EmptyView()
                    }
                }
                .onChange(of: manager.allScopedSessions.map(\.id)) { _, validIds in
                    if let wsSid = selectedWorkspaceSession, !validIds.contains(wsSid) {
                        selectedWorkspaceSession = nil
                        showDiffSheet = false
                    }
                    if let chatSid = selectedChatSession, !validIds.contains(chatSid) {
                        selectedChatSession = nil
                        showDiffSheet = false
                    }
                    if let searchSid = selectedSearchSession, !validIds.contains(searchSid) {
                        selectedSearchSession = nil
                        showDiffSheet = false
                    }
                }
                .modifier(ConversationActionsPresenter(
                    manager: manager,
                    renamingSession: $renamingSession,
                    deletingSession: $deletingSession
                ) { deletedId in
                    if selectedWorkspaceSession == deletedId {
                        selectedWorkspaceSession = nil
                        showDiffSheet = false
                    }
                    if selectedChatSession == deletedId {
                        selectedChatSession = nil
                        showDiffSheet = false
                    }
                    if selectedSearchSession == deletedId {
                        selectedSearchSession = nil
                        showDiffSheet = false
                    }
                })
            }
        }
        .environment(drafts)
        .onChange(of: manager.allScopedSessions.map(\.id)) { _, ids in
            drafts.retain(Set(ids))
        }
    }

    @ViewBuilder
    private var mobileTabView: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $selectedTab) {
                Tab("Workspace", systemImage: "square.stack.3d.up.fill", value: MobileTab.workspace) {
                    workspaceTabRoot(showInlineSearch: false)
                }

                Tab("Chat", systemImage: "bubble.left.and.bubble.right.fill", value: MobileTab.chat) {
                    chatTabRoot(showInlineSearch: false)
                }

                Tab("Hosts", systemImage: "server.rack", value: MobileTab.hosts) {
                    hostsTabRoot
                }

                Tab(value: MobileTab.search, role: .search) {
                    searchTabRoot
                }
            }
            .relativityTabSearchActivation()
        } else {
            TabView(selection: $selectedTab) {
                workspaceTabRoot(showInlineSearch: true)
                    .tabItem {
                        Label("Workspace", systemImage: "square.stack.3d.up.fill")
                    }
                    .tag(MobileTab.workspace)

                chatTabRoot(showInlineSearch: true)
                    .tabItem {
                        Label("Chat", systemImage: "bubble.left.and.bubble.right.fill")
                    }
                    .tag(MobileTab.chat)

                hostsTabRoot
                    .tabItem {
                        Label("Hosts", systemImage: "server.rack")
                    }
                    .tag(MobileTab.hosts)
                searchTabRoot
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    .tag(MobileTab.search)
            }
        }
    }

    private func workspaceTabRoot(showInlineSearch: Bool) -> some View {
        NavigationStack {
            Group {
                if manager.hosts.isEmpty {
                    PairingWelcomeView { activeModal = .pairHost }
                        .navigationTitle("Workspace")
                        .navigationBarTitleDisplayMode(.inline)
                } else {
                    SidebarView(
                        manager: manager,
                        selection: $selectedWorkspaceSession,
                        scope: .workspacesOnly,
                        showInlineSearch: showInlineSearch,
                        onNewChat: { activeModal = .newChat },
                        onNewWorkspaceSession: { ws in activeModal = .newWorkspaceSession(ws) },
                        onAddWorkspace: { preferred in activeModal = .addWorkspace(preferredHostId: preferred) },
                        onEditWorkspace: { ws in activeModal = .editWorkspace(ws) },
                        onRenameSession: { sess in renamingSession = sess },
                        onDeleteSession: { sess in deletingSession = sess }
                    )
                    .navigationTitle("Workspace")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                activeModal = .addWorkspace(preferredHostId: nil)
                            } label: {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 16, weight: .medium))
                            }
                            .accessibilityLabel("Add Workspace")
                        }
                    }
                }
            }
            .navigationDestination(item: $selectedWorkspaceSession) { sid in
                conversationDestination(for: sid)
            }
        }
    }

    private func chatTabRoot(showInlineSearch: Bool) -> some View {
        NavigationStack {
            Group {
                if manager.hosts.isEmpty {
                    PairingWelcomeView { activeModal = .pairHost }
                        .navigationTitle("Chat")
                        .navigationBarTitleDisplayMode(.inline)
                } else {
                    SidebarView(
                        manager: manager,
                        selection: $selectedChatSession,
                        scope: .chatsOnly,
                        showInlineSearch: showInlineSearch,
                        onNewChat: { activeModal = .newChat },
                        onNewWorkspaceSession: { ws in activeModal = .newWorkspaceSession(ws) },
                        onAddWorkspace: { preferred in activeModal = .addWorkspace(preferredHostId: preferred) },
                        onEditWorkspace: { ws in activeModal = .editWorkspace(ws) },
                        onRenameSession: { sess in renamingSession = sess },
                        onDeleteSession: { sess in deletingSession = sess }
                    )
                    .navigationTitle("Chat")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                activeModal = .newChat
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 16, weight: .semibold))
                            }
                            .keyboardShortcut("n", modifiers: .command)
                            .accessibilityLabel("New Chat")
                        }
                    }
                }
            }
            .navigationDestination(item: $selectedChatSession) { sid in
                conversationDestination(for: sid)
            }
        }
    }

    private var hostsTabRoot: some View {
        NavigationStack {
            HostsListView(manager: manager)
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var searchTabRoot: some View {
        NavigationStack {
            MobileGlobalSearchView(
                manager: manager,
                query: $searchQuery,
                onSelectSession: { sid in
                    selectedSearchSession = sid
                },
                onSelectWorkspace: { ws in
                    activeModal = .editWorkspace(ws)
                },
                onSelectHost: {
                    selectedTab = .hosts
                }
            )
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: "Search conversations, workspaces, or hosts...")
            .navigationDestination(item: $selectedSearchSession) { sid in
                conversationDestination(for: sid)
            }
        }
    }

    @ViewBuilder
    private func conversationDestination(for sid: ScopedSessionID) -> some View {
        ConversationCanvasView(
            manager: manager,
            scopedId: sid,
            onToggleDiff: { showDiffSheet = true },
            onRenameSession: {
                if let sess = manager.allScopedSessions.first(where: { $0.id == sid }) {
                    renamingSession = sess
                }
            },
            onDeleteSession: {
                if let sess = manager.allScopedSessions.first(where: { $0.id == sid }) {
                    deletingSession = sess
                }
            }
        )
        .id(sid)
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
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    private func mobileActiveSessionAccessory(_ item: ScopedSession) -> some View {
        let needsApproval = item.summary.runState == .waitingApproval || item.summary.pendingApprovalCount > 0
        let hostName = manager.host(for: item.hostId)?.displayName ?? item.hostId

        return Button {
            if item.summary.sessionKind == .chat {
                selectedTab = .chat
                selectedChatSession = item.id
            } else {
                selectedTab = .workspace
                selectedWorkspaceSession = item.id
            }
        } label: {
            HStack(spacing: 8) {
                if needsApproval {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                } else {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 7, height: 7)
                }

                Text(item.summary.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(hostName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var mobileClusterStatusAccessory: some View {
        let onlineCount = manager.onlineHostIds.count
        let totalCount = manager.hosts.count
        let isAnyConnecting = manager.hosts.contains {
            if case .connecting = (manager.hostStates[$0.id] ?? .disconnected) { return true }
            if case .reconnecting = (manager.hostStates[$0.id] ?? .disconnected) { return true }
            return false
        }
        let dotColor: Color = onlineCount > 0 ? .green : (isAnyConnecting ? .orange : .gray)
        let labelText: String = {
            if onlineCount == 0 && isAnyConnecting {
                return "Connecting to hosts..."
            }
            if totalCount == 1, let only = manager.hosts.first {
                let st = manager.hostStates[only.id] ?? .disconnected
                return "\(only.displayName) - \(st.shortLabel)"
            }
            return "\(onlineCount)/\(totalCount) Hosts Online"
        }()

        return Button {
            selectedTab = .hosts
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)

                Text(labelText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("Hosts")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MobileGlobalSearchView: View {
    let manager: MultiHostManager
    @Binding var query: String
    let onSelectSession: (ScopedSessionID) -> Void
    let onSelectWorkspace: (WorkspaceRecord) -> Void
    let onSelectHost: () -> Void

    private var matchingSessions: [ScopedSession] {
        let all = manager.allScopedSessions
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(all.prefix(12)) }
        return all.filter {
            $0.summary.title.lowercased().contains(q)
                || $0.summary.cwd.lowercased().contains(q)
                || (manager.host(for: $0.hostId)?.displayName.lowercased().contains(q) ?? false)
        }
    }

    private var matchingWorkspaces: [WorkspaceRecord] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return manager.workspaces }
        return manager.workspaces.filter {
            $0.displayName.lowercased().contains(q)
                || ($0.primaryPath?.lowercased().contains(q) ?? false)
        }
    }

    private var matchingHosts: [HostProfile] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return manager.hosts }
        return manager.hosts.filter {
            $0.displayName.lowercased().contains(q)
                || $0.endpointURL.lowercased().contains(q)
        }
    }

    var body: some View {
        List {
            if !matchingSessions.isEmpty {
                Section("Conversations") {
                    ForEach(matchingSessions) { item in
                        Button {
                            onSelectSession(item.id)
                        } label: {
                            SessionRowView(manager: manager, item: item, showHostBadge: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !matchingWorkspaces.isEmpty {
                Section("Workspaces") {
                    ForEach(matchingWorkspaces) { ws in
                        Button {
                            onSelectWorkspace(ws)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: ws.icon)
                                    .foregroundStyle(ws.accentColor.swiftUIColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ws.displayName)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if let primary = ws.primaryPath {
                                        Text(primary)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !matchingHosts.isEmpty {
                Section("Hosts") {
                    ForEach(matchingHosts) { host in
                        Button {
                            onSelectHost()
                        } label: {
                            HStack {
                                HostBadge(
                                    name: host.displayName,
                                    color: host.accentColor,
                                    isOnline: manager.hostStates[host.id]?.isConnected == true
                                )
                                Spacer()
                                Text(host.endpointURL)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .relativityAutomaticScrollEdges(.top)
        .relativitySoftScrollEdges(.bottom)
    }
}
#endif

private struct ConversationActionsPresenter: ViewModifier {
    let manager: MultiHostManager
    @Binding var renamingSession: ScopedSession?
    @Binding var deletingSession: ScopedSession?
    let onDeleted: (ScopedSessionID) -> Void

    @State private var deleteError: String?
    @State private var isDeleting = false

    private var deleteAlertBinding: Binding<Bool> {
        Binding(
            get: { deletingSession != nil },
            set: { if !$0 { deletingSession = nil } }
        )
    }

    private var deleteErrorBinding: Binding<Bool> {
        Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: $renamingSession) { session in
                RenameConversationSheet(manager: manager, session: session)
            }
            .alert(
                "Delete '\(deletingSession?.summary.title ?? "Conversation")'?",
                isPresented: deleteAlertBinding
            ) {
                Button("Delete Conversation", role: .destructive) {
                    guard let target = deletingSession, !isDeleting else { return }
                    isDeleting = true
                    Task {
                        do {
                            try await manager.deleteSession(target.id)
                            await MainActor.run {
                                isDeleting = false
                                deletingSession = nil
                                onDeleted(target.id)
                            }
                        } catch {
                            await MainActor.run {
                                isDeleting = false
                                deletingSession = nil
                                deleteError = error.localizedDescription
                            }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    deletingSession = nil
                }
            } message: {
                let title = deletingSession?.summary.title ?? "this conversation"
                Text("This removes '\(title)' and its Relativity transcript from this host. Project files and Git worktrees are kept.")
            }
            .alert("Could Not Delete Conversation", isPresented: deleteErrorBinding) {
                Button("OK", role: .cancel) { deleteError = nil }
            } message: {
                Text(deleteError ?? "Unknown error")
            }
    }
}

private struct RenameConversationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager
    let session: ScopedSession

    @State private var titleDraft: String
    @State private var errorMessage: String?
    @State private var isSaving = false
    @FocusState private var isTitleFocused: Bool

    init(manager: MultiHostManager, session: ScopedSession) {
        self.manager = manager
        self.session = session
        _titleDraft = State(initialValue: session.summary.title)
    }

    private var trimmedTitle: String {
        titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Conversation Title") {
                    TextField("Title", text: $titleDraft)
                        .focused($isTitleFocused)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Rename Conversation")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving..." : "Save") {
                        saveRename()
                    }
                    .disabled(trimmedTitle.isEmpty || isSaving)
                }
            }
            .onAppear {
                isTitleFocused = true
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 190)
        #endif
    }

    private func saveRename() {
        let nextTitle = trimmedTitle
        guard !nextTitle.isEmpty, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await manager.renameSession(session.id, title: nextTitle)
                await MainActor.run {
                    isSaving = false
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isSaving = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

#if DEBUG && os(macOS)
#Preview("Approval") {
    let manager = MultiHostManager.preview()
    GlobalApprovalBanner(manager: manager, approval: ScopedApproval(
        hostId: "preview-0", approvalId: "sample", sessionId: "sample-3",
        toolName: "shell", toolCall: .object(["command": .string("make test")]),
        options: [PermissionOption(optionId: "allow", name: "Allow once")],
        createdAt: "2026-12-18T00:00:00Z"
    )) {}
}
#Preview("Light · 1440 × 900") {
    let manager = MultiHostManager.preview()
    OverviewWorkspaceView(manager: manager, fixedHostId: nil, initialSession: manager.activeSessionId)
        .frame(width: 1440, height: 900)
        .preferredColorScheme(.light)
}
#Preview("Dark · 1440 × 900") {
    let manager = MultiHostManager.preview()
    OverviewWorkspaceView(manager: manager, fixedHostId: nil, initialSession: manager.activeSessionId)
        .frame(width: 1440, height: 900)
        .preferredColorScheme(.dark)
}
#endif
