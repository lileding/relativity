import RelativityCore
import SwiftUI

struct QuickSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager
    let onSelectSession: (ScopedSessionID) -> Void
    var onOpenHost: ((String) -> Void)? = nil
    var onSelectWorkspace: ((WorkspaceRecord) -> Void)? = nil
    var onNewChat: (() -> Void)? = nil
    var onAddWorkspace: (() -> Void)? = nil
    var onToggleDiff: (() -> Void)? = nil
    var onManageHosts: (() -> Void)? = nil

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isSearchFocused: Bool

    private var matchingSessions: [ScopedSession] {
        let all = manager.allScopedSessions
        guard !query.isEmpty else { return Array(all.prefix(16)) }
        let q = query.lowercased()
        return all.filter {
            $0.summary.title.lowercased().contains(q)
                || $0.summary.cwd.lowercased().contains(q)
                || (manager.host(for: $0.hostId)?.displayName.lowercased().contains(q) ?? false)
        }
    }

    private var matchingWorkspaces: [WorkspaceRecord] {
        let all = manager.workspaces
        guard !query.isEmpty else { return Array(all.prefix(8)) }
        let q = query.lowercased()
        return all.filter {
            $0.displayName.lowercased().contains(q)
                || ($0.primaryPath?.lowercased().contains(q) ?? false)
                || (manager.host(for: $0.hostId)?.displayName.lowercased().contains(q) ?? false)
        }
    }

    private var matchingHosts: [HostProfile] {
        guard !query.isEmpty else { return manager.hosts }
        let q = query.lowercased()
        return manager.hosts.filter {
            $0.displayName.lowercased().contains(q)
                || $0.endpointURL.lowercased().contains(q)
        }
    }

    #if os(macOS)
    private enum PaletteEntryKind {
        case session(ScopedSession)
        case workspace(WorkspaceRecord)
        case host(HostProfile)
        case action(String)
    }

    private struct PaletteEntry: Identifiable {
        let id: String
        let group: String
        let title: String
        let subtitle: String
        let badge: String?
        let dotColor: Color?
        let symbol: String?
        let kind: PaletteEntryKind
    }

    private var quickActionEntries: [PaletteEntry] {
        var list: [PaletteEntry] = []
        if onNewChat != nil {
            list.append(PaletteEntry(
                id: "act:newChat",
                group: "Quick Actions",
                title: "New Global Chat",
                subtitle: "Select host and start an independent chat",
                badge: "Cmd+N",
                dotColor: nil,
                symbol: "plus.bubble",
                kind: .action("newChat")
            ))
        }
        if onAddWorkspace != nil {
            list.append(PaletteEntry(
                id: "act:addWs",
                group: "Quick Actions",
                title: "Add Workspace...",
                subtitle: "Configure remote repositories and worktrees",
                badge: nil,
                dotColor: nil,
                symbol: "folder.badge.plus",
                kind: .action("addWs")
            ))
        }
        if onToggleDiff != nil {
            list.append(PaletteEntry(
                id: "act:diff",
                group: "Quick Actions",
                title: "Toggle Diff Inspector",
                subtitle: "Show or hide git changes for current session",
                badge: "Cmd+D",
                dotColor: nil,
                symbol: "sidebar.right",
                kind: .action("diff")
            ))
        }
        if onManageHosts != nil {
            list.append(PaletteEntry(
                id: "act:hosts",
                group: "Quick Actions",
                title: "Manage Hosts...",
                subtitle: "View endpoints, harnesses, worktrees and pairing",
                badge: nil,
                dotColor: nil,
                symbol: "server.rack",
                kind: .action("hosts")
            ))
        }
        guard !query.isEmpty else { return list }
        let q = query.lowercased()
        return list.filter {
            $0.title.lowercased().contains(q)
                || $0.subtitle.lowercased().contains(q)
                || "quick actions".contains(q)
        }
    }

    private var paletteEntries: [PaletteEntry] {
        var items: [PaletteEntry] = []
        for s in matchingSessions {
            let hostName = manager.host(for: s.hostId)?.displayName ?? s.hostId
            let folderName = URL(fileURLWithPath: s.summary.cwd).lastPathComponent
            let sub = s.summary.sessionKind == .workspace ? "\(folderName) - \(hostName)" : "Global Chat - \(hostName)"
            items.append(PaletteEntry(
                id: "sess:\(s.id.hostId):\(s.id.sessionId)",
                group: "Conversations",
                title: s.summary.title,
                subtitle: sub,
                badge: s.summary.runState == .idle ? nil : s.summary.runState.badgeLabel,
                dotColor: s.summary.runState.badgeColor,
                symbol: nil,
                kind: .session(s)
            ))
        }
        for ws in matchingWorkspaces {
            let hostName = manager.host(for: ws.hostId)?.displayName ?? ws.hostId
            let dirCount = ws.directories.count
            let countLabel = "\(dirCount) \(dirCount == 1 ? "dir" : "dirs")"
            items.append(PaletteEntry(
                id: "ws:\(ws.id)",
                group: "Workspaces",
                title: ws.displayName,
                subtitle: "\(countLabel) - \(hostName) - \(ws.primaryPath ?? "")",
                badge: "Edit",
                dotColor: nil,
                symbol: ws.icon,
                kind: .workspace(ws)
            ))
        }
        if onOpenHost != nil {
            for host in matchingHosts {
                let st = manager.hostStates[host.id] ?? .disconnected
                items.append(PaletteEntry(
                    id: "host:\(host.id)",
                    group: "Hosts",
                    title: host.displayName,
                    subtitle: host.endpointURL,
                    badge: st.shortLabel,
                    dotColor: st.statusColor,
                    symbol: nil,
                    kind: .host(host)
                ))
            }
        }
        items.append(contentsOf: quickActionEntries)
        return items
    }
    #endif

    var body: some View {
        #if os(macOS)
        macSpotlightBody
            .frame(width: 560, height: 440)
            .relativitySheetSurface(focused: false)
        #else
        iosListBody
        #endif
    }

    #if os(macOS)
    private var macSpotlightBody: some View {
        let entries = paletteEntries
        let clampedIndex = entries.isEmpty ? 0 : min(max(selectedIndex, 0), entries.count - 1)
        let groupOrder = ["Conversations", "Workspaces", "Hosts", "Quick Actions"]

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.accentColor)

                TextField("Search conversations, workspaces, hosts or commands...", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14.5))
                    .focused($isSearchFocused)
                    .onSubmit {
                        if !entries.isEmpty {
                            activate(entries[clampedIndex])
                        }
                    }

                if !query.isEmpty {
                    Button {
                        query = ""
                        selectedIndex = 0
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Button("Esc") {
                    dismiss()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            Divider()

            if entries.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text("No matching conversations, workspaces, or commands")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(groupOrder, id: \.self) { groupName in
                                let groupEntries = entries.enumerated().filter { $0.element.group == groupName }
                                if !groupEntries.isEmpty {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(groupName.uppercased())
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                            .padding(.horizontal, 10)
                                            .padding(.top, 2)

                                        ForEach(groupEntries, id: \.element.id) { idx, entry in
                                            let isSelected = idx == clampedIndex
                                            Button {
                                                activate(entry)
                                            } label: {
                                                macPaletteRow(entry, isSelected: isSelected)
                                            }
                                            .buttonStyle(.plain)
                                            .id(entry.id)
                                            .onHover { hovering in
                                                if hovering {
                                                    selectedIndex = idx
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: clampedIndex) { _, newIdx in
                        if entries.indices.contains(newIdx) {
                            withAnimation(.easeOut(duration: 0.1)) {
                                proxy.scrollTo(entries[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }

            Divider()

            HStack {
                Text("Up/Down Navigate   Return Open   Esc Dismiss")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                Text("\(entries.count) \(entries.count == 1 ? "result" : "results")")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.03))
        }
        .onAppear {
            isSearchFocused = true
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            if !entries.isEmpty {
                selectedIndex = min(clampedIndex + 1, entries.count - 1)
            }
            return .handled
        }
        .onKeyPress(.upArrow) {
            if !entries.isEmpty {
                selectedIndex = max(clampedIndex - 1, 0)
            }
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func macPaletteRow(_ entry: PaletteEntry, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            if let symbol = entry.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? .white : .secondary)
                    .frame(width: 18)
            } else if let dotColor = entry.dotColor {
                Circle()
                    .fill(isSelected ? Color.white : dotColor)
                    .frame(width: 7, height: 7)
                    .frame(width: 18)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                Text(entry.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.82) : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let badge = entry.badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isSelected ? .white : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(
                        isSelected ? Color.white.opacity(0.22) : Color.primary.opacity(0.06),
                        in: Capsule()
                    )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Color.accentColor : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func activate(_ entry: PaletteEntry) {
        switch entry.kind {
        case .session(let sess):
            onSelectSession(sess.id)
            dismiss()
        case .workspace(let ws):
            if let recent = manager.allScopedSessions.first(where: {
                $0.hostId == ws.hostId && ws.containsDirectory($0.summary.cwd)
            }) {
                onSelectSession(recent.id)
                dismiss()
            } else if let onSelectWorkspace {
                dismiss()
                onSelectWorkspace(ws)
            }
        case .host(let host):
            onOpenHost?(host.id)
            dismiss()
        case .action(let key):
            dismiss()
            switch key {
            case "newChat": onNewChat?()
            case "addWs": onAddWorkspace?()
            case "diff": onToggleDiff?()
            case "hosts": onManageHosts?()
            default: break
            }
        }
    }
    #endif

    #if !os(macOS)
    private var iosListBody: some View {
        NavigationStack {
            List {
                if !matchingSessions.isEmpty {
                    Section("Conversations") {
                        ForEach(matchingSessions) { item in
                            Button {
                                onSelectSession(item.id)
                                dismiss()
                            } label: {
                                SessionRowView(manager: manager, item: item, showHostBadge: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let onOpenHost, !matchingHosts.isEmpty {
                    Section("Open Host Window") {
                        ForEach(matchingHosts) { host in
                            Button {
                                onOpenHost(host.id)
                                dismiss()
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
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Jump to conversation or host...")
            .navigationTitle("Quick Switcher")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
    #endif
}
