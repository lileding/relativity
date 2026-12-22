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
            OverviewWorkspaceView(manager: manager, fixedHostId: nil, initialSession: manager.activeSessionId)
                .task { if !Self.previewSession { await manager.startAll() } }
                .onOpenURL { url in
                    guard !Self.previewSession else { return }
                    Task { _ = try? await manager.pair(uriString: url.absoluteString) }
                }
        }
        .commands { MobileWorkspaceCommands() }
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
#else
extension FocusedValues {
    @Entry fileprivate var mobileModal: Binding<ActiveModal?>?
}

private struct MobileWorkspaceCommands: Commands {
    @FocusedValue(\.mobileModal) private var modal

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Quick Switcher") { modal?.wrappedValue = .quickSwitcher }
                .keyboardShortcut("k", modifiers: .command)
            Button("New Chat") { modal?.wrappedValue = .newChat }
                .keyboardShortcut("n", modifiers: .command)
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
    #if os(iOS)
    case hostPicker
    #endif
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
        #if os(iOS)
        case .hostPicker: return "hostPicker"
        #endif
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

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var drafts = MobileDrafts()
    @State private var transcriptPreloader = TranscriptPreloader()
    @State private var visibility: NavigationSplitViewVisibility = .all
    #endif
    @State private var selectedSession: ScopedSessionID?
    @State private var selectedHostFilterId: String? = nil
    @State private var showDiffInspector = false
    @State private var activeModal: ActiveModal?
    @State private var renamingSession: ScopedSession?
    @State private var deletingSession: ScopedSession?

    init(manager: MultiHostManager, fixedHostId: String?, initialSession: ScopedSessionID? = nil) {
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

    private func newChat() {
        activeModal = manager.hosts.isEmpty ? .pairHost : .newChat
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            SidebarView(
                manager: manager,
                selection: $selectedSession,
                fixedHostId: fixedHostId,
                externalHostFilterId: fixedHostId == nil ? $selectedHostFilterId : nil,
                onNewChat: newChat,
                onNewWorkspaceSession: { ws in activeModal = .newWorkspaceSession(ws) },
                onAddWorkspace: { preferred in activeModal = .addWorkspace(preferredHostId: preferred) },
                onEditWorkspace: { ws in activeModal = .editWorkspace(ws) },
                onRenameSession: { sess in renamingSession = sess },
                onDeleteSession: { sess in deletingSession = sess },
                onOpenHostWindow: openHostWindowAction
            )
            sidebarHostFooter
        }
    }

    private func conversation(_ selectedSession: ScopedSessionID) -> some View {
        ConversationCanvasView(
            manager: manager,
            scopedId: selectedSession,
            onSelectSession: { self.selectedSession = $0 },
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
    }

    @ViewBuilder
    private var detail: some View {
        if let selectedSession {
            conversation(selectedSession)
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

    @ViewBuilder
    private var changes: some View {
        if showDiffInspector, let selectedSession,
            let summary = manager.sessionSummary(for: selectedSession)
        {
            DiffInspectorView(
                manager: manager,
                scopedSessionId: selectedSession,
                cwd: summary.cwd
            )
            .id(selectedSession)
        } else {
            ContentUnavailableView("No Diff", systemImage: "doc.text")
        }
    }

    #if os(macOS)
    private var navigation: some View {
        NavigationSplitView {
            sidebar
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
                        .help("Quick Switcher (Cmd+K)")
                    }
                }
        } detail: {
            detail
        }
        .relativityFloatingToolbar()
        .navigationTitle(windowTitle)
        .inspector(isPresented: inspectorPresentation) {
            changes.inspectorColumnWidth(min: 300, ideal: 380, max: 540)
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
    }
    #else
    private var mobileSidebar: some View {
        sidebar
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(windowTitle).font(.title2.bold()).fixedSize()
                }
                .relativityHideSharedBackground()
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: newChat) {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                }
            }
    }

    private var mobileChanges: some View {
        NavigationStack {
            changes
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { showDiffInspector = false }
                    }
                }
        }
    }

    private var tablet: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            mobileSidebar.navigationSplitViewColumnWidth(min: 280, ideal: 308, max: 360)
        } detail: {
            detail
        }
    }

    private var navigation: some View {
        GeometryReader { geometry in
            let wide = sizeClass == .regular && geometry.size.width >= 1060
            Group {
                if sizeClass == .compact {
                    NavigationStack {
                        if manager.hosts.isEmpty {
                            PairingWelcomeView { activeModal = .pairHost }
                                .navigationTitle(windowTitle)
                        } else {
                            mobileSidebar
                                .navigationDestination(item: $selectedSession) { id in
                                    conversation(id)
                                }
                        }
                    }
                } else {
                    Group {
                        if wide {
                            tablet.navigationSplitViewStyle(.balanced)
                        } else {
                            tablet.navigationSplitViewStyle(.prominentDetail)
                        }
                    }
                    .onChange(of: wide, initial: true) { _, wide in
                        visibility = wide || selectedSession == nil ? .all : .detailOnly
                    }
                    .onChange(of: selectedSession) { _, selection in
                        if !wide { visibility = selection == nil ? .all : .detailOnly }
                    }
                }
            }
            .inspector(isPresented: wide ? inspectorPresentation : .constant(false)) {
                mobileChanges
                    .inspectorColumnWidth(min: 300, ideal: 350, max: 420)
            }
            .sheet(isPresented: wide ? .constant(false) : inspectorPresentation) {
                mobileChanges
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .environment(drafts)
        .environment(transcriptPreloader)
        .task(id: selectedSession) {
            // Keep setup out of the navigation transition.
            do {
                try await Task.sleep(for: .milliseconds(600))
                transcriptPreloader.prepare()
            } catch is CancellationError {
                return
            } catch {
                assertionFailure(error.localizedDescription)
            }
        }
        .focusedSceneValue(\.mobileModal, $activeModal)
    }
    #endif

    var body: some View {
        navigation
            .onChange(of: manager.hosts.map(\.id)) { _, ids in
                if let selectedHostFilterId, !ids.contains(selectedHostFilterId) { self.selectedHostFilterId = nil }
            }
            .onChange(of: selectedSession) { _, _ in
                #if os(macOS)
                if !isWorkspaceSession { showDiffInspector = false }
                #else
                showDiffInspector = false
                #endif
            }
            .sheet(item: $activeModal) { modal in
                switch modal {
                case .newChat:
                    NewSessionSheet(
                        manager: manager, initialKind: .chat, preferredHostId: fixedHostId ?? selectedHostFilterId
                    ) { created in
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
                #if os(iOS)
                case .hostPicker:
                    hostPicker
                #endif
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
                        onNewChat: newChat,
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
                #if os(iOS)
                drafts.retain(Set(validIds))
                #endif
                if let current = selectedSession, !validIds.contains(current) {
                    selectedSession = nil
                    showDiffInspector = false
                }
            }
            .modifier(
                ConversationActionsPresenter(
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
                Button {
                    activeModal = .hostPicker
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

    #if os(iOS)
    private var hostPicker: some View {
        NavigationStack {
            List {
                Button {
                    selectedHostFilterId = nil
                    activeModal = nil
                } label: {
                    HStack {
                        Label("All Hosts", systemImage: "server.rack")
                        Spacer()
                        if selectedHostFilterId == nil { Image(systemName: "checkmark").foregroundStyle(.blue) }
                    }
                }
                .foregroundStyle(.primary)
                ForEach(manager.hosts) { host in
                    let state = manager.hostStates[host.id] ?? .disconnected
                    Button {
                        selectedHostFilterId = host.id
                        activeModal = nil
                    } label: {
                        HStack {
                            Image(systemName: "server.rack").foregroundStyle(host.accentColor.swiftUIColor)
                            Text(host.displayName).foregroundStyle(Color.primary)
                            Spacer()
                            if selectedHostFilterId == host.id { Image(systemName: "checkmark") }
                            Circle().fill(state.statusColor).frame(width: 8, height: 8)
                                .accessibilityLabel(state.shortLabel)
                        }
                    }
                }
                Button {
                    activeModal = .hostsManager
                } label: {
                    Label("Manage Hosts…", systemImage: "gearshape")
                }
                Button {
                    activeModal = .pairHost
                } label: {
                    Label("Add Host…", systemImage: "plus")
                }
            }
            .navigationTitle("Hosts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { activeModal = nil }
                }
            }
        }
        .tint(.blue)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
    #endif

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
            .font(.body.weight(.medium))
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
                .font(.callout.monospacedDigit())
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
        .frame(maxWidth: .infinity, minHeight: 36)
        #else
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 46)
        #endif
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
