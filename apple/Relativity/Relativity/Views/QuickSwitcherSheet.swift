import RelativityCore
import SwiftUI

struct QuickSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager
    let onSelectSession: (ScopedSessionID) -> Void
    var onOpenHost: ((String) -> Void)? = nil

    @State private var query: String = ""

    private var matchingSessions: [ScopedSession] {
        let all = manager.allScopedSessions
        guard !query.isEmpty else { return Array(all.prefix(20)) }
        let q = query.lowercased()
        return all.filter {
            $0.summary.title.lowercased().contains(q)
                || $0.summary.cwd.lowercased().contains(q)
                || (manager.host(for: $0.hostId)?.displayName.lowercased().contains(q) ?? false)
        }
    }

    private var matchingHosts: [HostProfile] {
        guard !query.isEmpty else { return manager.hosts }
        let q = query.lowercased()
        return manager.hosts.filter { $0.displayName.lowercased().contains(q) }
    }

    var body: some View {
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
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #endif
    }
}
