import RelativityCore
import SwiftUI

struct HostsListView: View {
    let manager: MultiHostManager
    var onOpenHostWindow: ((String) -> Void)? = nil

    @State private var showPairSheet = false
    @State private var showClusterSheet = false

    private var runningSessionCount: Int {
        manager.allScopedSessions.filter {
            $0.summary.runState == .running || $0.summary.runState == .waitingApproval
        }.count
    }

    var body: some View {
        List {
            #if os(iOS)
            if !manager.hosts.isEmpty {
                Section {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        hostsOverviewTile(
                            title: "Hosts Online",
                            value: "\(manager.onlineHostIds.count) / \(manager.hosts.count)",
                            dotColor: manager.onlineHostIds.isEmpty ? .gray : .green
                        )
                        hostsOverviewTile(
                            title: "Active Runs",
                            value: "\(runningSessionCount) running",
                            dotColor: runningSessionCount > 0 ? .blue : .secondary
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }
            #endif

            if manager.hosts.isEmpty {
                ContentUnavailableView(
                    "No Hosts Paired",
                    systemImage: "server.rack",
                    description: Text("Run `relativityd` on your Mac or Linux server and pair via URI or QR code.")
                )
            } else {
                Section("Paired Hosts") {
                    ForEach(manager.hosts) { host in
                        let st = manager.hostStates[host.id] ?? .disconnected
                        let info = manager.hostInfos[host.id]
                        let readyHarnesses = info?.harnesses.filter(\.available).count ?? 0

                        NavigationLink {
                            HostDetailView(manager: manager, host: host, onOpenHostWindow: onOpenHostWindow)
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(host.accentColor.swiftUIColor.opacity(0.16))
                                        .frame(width: 34, height: 34)
                                    Image(systemName: "server.rack")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(host.accentColor.swiftUIColor)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.displayName)
                                        .font(.headline)
                                    Text(host.endpointURL)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if let info {
                                        Text("v\(info.daemonVersion) (\(info.os)) - \(readyHarnesses) harnesses")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 6)
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(st.statusColor)
                                        .frame(width: 6, height: 6)
                                    Text(st.shortLabel)
                                        .font(.caption2.weight(.semibold))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(st.statusColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(st.statusColor)
                            }
                            .padding(.vertical, 4)
                        }
                        .contextMenu {
                            if let onOpenHostWindow {
                                Button("Open in New Window") {
                                    onOpenHostWindow(host.id)
                                }
                            }
                            Button("Delete Host", role: .destructive) {
                                Task { try? await manager.removeHost(hostId: host.id) }
                            }
                        }
                    }
                }
            }

            Section("Pairing & Cluster Sync") {
                Button {
                    showPairSheet = true
                } label: {
                    Label("Pair New Host (QR / URI)", systemImage: "qrcode.viewfinder")
                }

                Button {
                    showClusterSheet = true
                } label: {
                    Label("Export / Import Cluster Bundle", systemImage: "square.and.arrow.up.on.square")
                }
            }
        }
        .relativityAutomaticScrollEdges(.top)
        .relativitySoftScrollEdges(.bottom)
        .navigationTitle("Hosts")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showPairSheet = true
                } label: {
                    Label("Pair Host", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showPairSheet) {
            PairHostSheet(manager: manager)
        }
        .sheet(isPresented: $showClusterSheet) {
            ClusterBundleSheet(manager: manager)
        }
    }

    #if os(iOS)
    private func hostsOverviewTile(title: String, value: String, dotColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    #endif
}

struct HostDetailView: View {
    let manager: MultiHostManager
    let host: HostProfile
    var onOpenHostWindow: ((String) -> Void)? = nil
    @Environment(\.openURL) private var openURL

    @State private var inventory: AdminInventory?
    @State private var worktrees: [WorktreeInfo] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var state: HostConnectionState {
        manager.hostStates[host.id] ?? .disconnected
    }

    private var hostInfo: HostInfo? {
        manager.hostInfos[host.id]
    }

    private var adminConsoleURL: URL? {
        guard var comps = URLComponents(string: host.endpointURL) else { return nil }
        if comps.scheme == "ws" { comps.scheme = "http" }
        if comps.scheme == "wss" { comps.scheme = "https" }
        comps.path = "/admin"
        if let token = manager.keychainStore.token(for: host.id), !token.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        return comps.url
    }

    var body: some View {
        Form {
            Section("Connection") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                    hostTelemetryTile(title: "Status", value: state.shortLabel, dotColor: state.statusColor)
                    hostTelemetryTile(title: "Endpoint", value: host.endpointURL, monospaced: true)
                    if let hostInfo {
                        hostTelemetryTile(title: "Platform", value: "v\(hostInfo.daemonVersion) (\(hostInfo.os)/\(hostInfo.arch))")
                    }
                }
                .padding(.vertical, 4)

                HStack(spacing: 10) {
                    if let onOpenHostWindow {
                        Button("Open Host Window") {
                            onOpenHostWindow(host.id)
                        }
                        .relativityGlassButton(prominent: false)
                    }
                    Button("Reconnect") {
                        Task { await manager.connection(for: host.id)?.reconnectNow() }
                    }
                    .relativityGlassButton(prominent: false)
                }
            }

            if let harnesses = hostInfo?.harnesses, !harnesses.isEmpty {
                Section("Available Harnesses") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], spacing: 8) {
                        ForEach(harnesses) { harness in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(harness.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Spacer()
                                    Text(harness.available ? "Ready" : "Off")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(harness.available ? .green : .secondary)
                                }
                                Text(harness.version ?? harness.id)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(harness.available ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(harness.available ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08), lineWidth: 0.75)
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section("Managed Git Worktrees") {
                if worktrees.isEmpty {
                    Text("No active worktrees.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(worktrees) { wt in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(wt.branch ?? wt.sessionId)
                                    .font(.subheadline.monospaced())
                                Text(wt.worktreePath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if wt.isDirty {
                                Text("dirty")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.12), in: Capsule())
                            }
                            Button("Cleanup") {
                                Task { await cleanupWorktree(wt) }
                            }
                            .relativityGlassButton(prominent: false)
                            .controlSize(.mini)
                        }
                    }
                }
            }

            Section("MCP Servers") {
                if let mcp = inventory?.mcpServers, !mcp.isEmpty {
                    ForEach(mcp) { server in
                        Toggle(isOn: Binding(
                            get: { server.enabled },
                            set: { newValue in
                                Task { await toggle(kind: "mcp", name: server.name, enabled: newValue) }
                            }
                        )) {
                            VStack(alignment: .leading) {
                                Text(server.name)
                                Text(server.target ?? server.transport)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                    }
                } else {
                    Text("No MCP servers reported.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Plugins") {
                if let plugins = inventory?.plugins, !plugins.isEmpty {
                    ForEach(plugins) { plugin in
                        Toggle(isOn: Binding(
                            get: { plugin.enabled },
                            set: { newValue in
                                Task { await toggle(kind: "plugin", name: plugin.name, enabled: newValue) }
                            }
                        )) {
                            VStack(alignment: .leading) {
                                Text(plugin.name)
                                if let ver = plugin.version {
                                    Text("v\(ver)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .toggleStyle(.switch)
                    }
                } else {
                    Text("No plugins reported.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let skills = inventory?.skills, !skills.isEmpty {
                Section("Skills") {
                    ForEach(skills) { skill in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(skill.name).font(.subheadline.weight(.medium))
                                Spacer()
                                Text(skill.source).font(.caption2).foregroundStyle(.secondary)
                            }
                            if let desc = skill.description {
                                Text(desc).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            if let adminConsoleURL {
                Section("Administration") {
                    Button {
                        openURL(adminConsoleURL)
                    } label: {
                        Label("Open Admin Console", systemImage: "safari")
                    }
                    .relativityGlassButton(prominent: false)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(host.displayName)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading || !state.isConnected)
            }
        }
        .task(id: host.id) {
            if state.isConnected {
                await refresh()
            }
        }
    }

    private func hostTelemetryTile(
        title: String,
        value: String,
        dotColor: Color? = nil,
        monospaced: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                }
                Text(value)
                    .font(.system(size: 12, weight: .medium, design: monospaced ? .monospaced : .default))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func refresh() async {
        guard let conn = manager.connection(for: host.id) else { return }
        isLoading = true
        errorMessage = nil
        do {
            async let invTask = conn.fetchAdminInventory()
            async let wtTask = conn.listWorktrees()
            inventory = try await invTask
            worktrees = try await wtTask
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func toggle(kind: String, name: String, enabled: Bool) async {
        guard let conn = manager.connection(for: host.id) else { return }
        do {
            _ = try await conn.toggleAdminItem(kind: kind, name: name, enabled: enabled)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func cleanupWorktree(_ wt: WorktreeInfo) async {
        guard let conn = manager.connection(for: host.id) else { return }
        do {
            try await conn.cleanupWorktree(sessionId: wt.sessionId, deleteBranch: true, force: wt.isDirty)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct PairHostSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager

    @State private var pairURI: String = ""
    @State private var showScanner = false
    @State private var errorMessage: String?

    private var normalizedURI: String {
        pairURI.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private var parsedPayload: PairingPayload? {
        PairingPayload.parse(normalizedURI)
    }

    private var nextAccentColor: HostAccentColor {
        HostAccentColor.allCases[manager.hosts.count % HostAccentColor.allCases.count]
    }

    private var editorBorderColor: Color {
        if parsedPayload != nil {
            return .green.opacity(0.6)
        }
        if !normalizedURI.isEmpty {
            return .orange.opacity(0.55)
        }
        return Color.primary.opacity(0.12)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                RadialGradient(
                    colors: [Color.accentColor.opacity(0.10), Color.clear],
                    center: .top,
                    startRadius: 20,
                    endRadius: 340
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 18) {
                        headerSection

                        #if os(iOS)
                        scanCardSection

                        HStack(spacing: 12) {
                            Rectangle()
                                .fill(Color.primary.opacity(0.12))
                                .frame(height: 0.5)
                            Text("OR")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Rectangle()
                                .fill(Color.primary.opacity(0.12))
                                .frame(height: 0.5)
                        }
                        .padding(.horizontal, 8)
                        #endif

                        urlEditorCardSection

                        if let errorMessage {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.octagon.fill")
                                    .foregroundStyle(.red)
                                Text(errorMessage)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                Spacer()
                            }
                            .padding(12)
                            .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }

                        Button {
                            pairWithURI()
                        } label: {
                            Label("Pair Host", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .relativityGlassButton(prominent: true)
                        .controlSize(.large)
                        .disabled(parsedPayload == nil)
                        .keyboardShortcut(.return, modifiers: .command)
                    }
                    .padding(20)
                }
            }
            #if os(iOS)
            .navigationTitle("Pair Host")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showScanner) {
                QRScannerView { scanned in
                    pairURI = scanned
                    showScanner = false
                    pairWithURI()
                }
            }
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 480)
        .frame(minHeight: 390, idealHeight: 420)
        #else
        .presentationDragIndicator(.visible)
        #endif
    }

    private var headerSection: some View {
        VStack(spacing: 10) {
            Image(systemName: "link.badge.plus")
                .font(.title2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 52, height: 52)
                .relativityGlassCard(cornerRadius: 26, tint: Color.accentColor.opacity(0.18))

            Text("Pair a Host")
                .font(.title3.weight(.semibold))

            Text("Run relativityd pair on your host, then scan the QR code or paste the pairing URL.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .padding(.top, 2)
    }

    #if os(iOS)
    private var scanCardSection: some View {
        Button {
            showScanner = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 42, height: 42)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Scan QR Code")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("Point camera at terminal QR code")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .relativityGlassCard(cornerRadius: 20, tint: Color.accentColor.opacity(0.16), interactive: true)
    }
    #endif

    private var urlEditorCardSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("Pair URL", systemImage: "link")
                    .font(.subheadline.weight(.semibold))

                Spacer()

                if !pairURI.isEmpty {
                    Button("Clear") {
                        pairURI = ""
                        errorMessage = nil
                    }
                    .controlSize(.small)
                    .relativityGlassButton(prominent: false)
                }

                Button {
                    if let clip = PlatformClipboard.readString() {
                        pairURI = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                        errorMessage = nil
                    }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                }
                .controlSize(.small)
                .relativityGlassButton(prominent: false)
            }

            ZStack(alignment: .topLeading) {
                if pairURI.isEmpty {
                    Text("relativity://pair?v=2&id=...&name=...&url=...&token=...")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 12)
                        .allowsHitTesting(false)
                }

                TextEditor(text: $pairURI)
                    .font(.system(.callout, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 96, maxHeight: 136)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(editorBorderColor, lineWidth: 1)
            )

            if let payload = parsedPayload {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(payload.name)
                            .font(.subheadline.weight(.semibold))
                        Text(payload.endpointURL)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if !normalizedURI.isEmpty {
                Label("Expected a relativity://pair?v=2&... link", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
        .relativityGlassCard(cornerRadius: 20)
    }

    private func pairWithURI() {
        let target = normalizedURI
        guard !target.isEmpty else { return }
        Task {
            do {
                _ = try await manager.pair(uriString: target, accentColor: nextAccentColor)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct ClusterBundleSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager

    @State private var importText: String = ""
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Export Current Hosts") {
                    Button("Copy Cluster Bundle JSON") {
                        do {
                            let bundle = try manager.keychainStore.exportClusterBundleJSON()
                            PlatformClipboard.copy(bundle)
                            statusMessage = "Copied encrypted host profiles to clipboard."
                        } catch {
                            statusMessage = error.localizedDescription
                        }
                    }
                }

                Section("Import Cluster Bundle") {
                    TextEditor(text: $importText)
                        .font(.caption.monospaced())
                        .frame(minHeight: 110)
                    Button("Import Bundle") {
                        Task {
                            do {
                                let imported = try manager.keychainStore.importClusterBundleJSON(importText)
                                manager.reloadStoresFromDisk()
                                await manager.startAll()
                                statusMessage = "Imported \(imported.count) host(s)."
                            } catch {
                                statusMessage = error.localizedDescription
                            }
                        }
                    }
                    .disabled(importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Cluster Bundle")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #else
        .presentationDragIndicator(.visible)
        #endif
    }
}
