import RelativityCore
import SwiftUI

struct HostsListView: View {
    let manager: MultiHostManager
    var onOpenHostWindow: ((String) -> Void)? = nil

    @State private var showPairSheet = false
    @State private var showClusterSheet = false

    var body: some View {
        List {
            if manager.hosts.isEmpty {
                ContentUnavailableView(
                    "No Hosts Paired",
                    systemImage: "server.rack",
                    description: Text("Run `relativityd` on your Mac or Linux server and pair via URI or QR code.")
                )
            } else {
                ForEach(manager.hosts) { host in
                    NavigationLink {
                        HostDetailView(manager: manager, host: host, onOpenHostWindow: onOpenHostWindow)
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(manager.hostStates[host.id]?.statusColor ?? .gray)
                                .frame(width: 9, height: 9)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.displayName)
                                    .font(.headline)
                                Text(host.endpointURL)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(manager.hostStates[host.id]?.shortLabel ?? "Offline")
                                .font(.caption)
                                .foregroundStyle(.secondary)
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

            Section("Cluster Sync & Fallback") {
                Button {
                    showClusterSheet = true
                } label: {
                    Label("Export / Import Cluster Bundle", systemImage: "square.and.arrow.up.on.square")
                }
            }
        }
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
                LabeledContent("Status", value: state.shortLabel)
                LabeledContent("Endpoint", value: host.endpointURL)
                if let hostInfo {
                    LabeledContent("Daemon", value: "v\(hostInfo.daemonVersion) (\(hostInfo.os)/\(hostInfo.arch))")
                }
                if let onOpenHostWindow {
                    Button("Open Host Window") {
                        onOpenHostWindow(host.id)
                    }
                }
                Button("Reconnect") {
                    Task { await manager.connection(for: host.id)?.reconnectNow() }
                }
            }

            if let harnesses = hostInfo?.harnesses, !harnesses.isEmpty {
                Section("Available Harnesses") {
                    ForEach(harnesses) { harness in
                        HStack {
                            Text(harness.name)
                            Spacer()
                            Text(harness.version ?? (harness.available ? "ready" : "unavailable"))
                                .font(.caption.monospaced())
                                .foregroundStyle(harness.available ? .green : .secondary)
                        }
                    }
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
                            }
                            Button("Clean") {
                                Task { await cleanupWorktree(wt) }
                            }
                            .buttonStyle(.bordered)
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
    @State private var manualName: String = ""
    @State private var manualURL: String = ""
    @State private var manualToken: String = ""
    @State private var accentColor: HostAccentColor = .blue
    @State private var showScanner = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Quick Pair via URI or QR") {
                    #if os(iOS)
                    Button {
                        showScanner = true
                    } label: {
                        Label("Scan Terminal QR Code", systemImage: "qrcode.viewfinder")
                    }
                    #endif

                    TextField("relativity://pair?v=2&...", text: $pairURI)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    HStack {
                        Button("Paste from Clipboard") {
                            if let clip = PlatformClipboard.readString() {
                                pairURI = clip
                            }
                        }
                        Spacer()
                        Button("Pair URI") {
                            pairWithURI()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(PairingPayload.parse(pairURI) == nil)
                    }
                }

                Section("Manual Configuration") {
                    TextField("Host Name (e.g. gpu-01)", text: $manualName)
                    TextField("WebSocket URL (wss://host.ts.net/ws/v2)", text: $manualURL)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    SecureField("Bearer Token", text: $manualToken)
                    Picker("Accent Color", selection: $accentColor) {
                        ForEach(HostAccentColor.allCases, id: \.self) { color in
                            Text(color.rawValue.capitalized).tag(color)
                        }
                    }
                    Button("Save Manual Host") {
                        pairManual()
                    }
                    .disabled(manualURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || manualToken.isEmpty)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle("Pair Host")
            #if os(iOS)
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
        .frame(minWidth: 460, minHeight: 380)
        #endif
    }

    private func pairWithURI() {
        Task {
            do {
                _ = try await manager.pair(uriString: pairURI, accentColor: accentColor)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func pairManual() {
        let profile = HostProfile(
            id: UUID().uuidString,
            displayName: manualName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Host" : manualName,
            endpointURL: manualURL.trimmingCharacters(in: .whitespacesAndNewlines),
            accentColor: accentColor
        )
        Task {
            do {
                try await manager.upsertHost(profile, token: manualToken)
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
        #endif
    }
}
