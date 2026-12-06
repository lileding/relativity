import RelativityCore
import SwiftUI

struct AddWorkspaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager

    @State private var selectedHostId: String
    @State private var displayName: String = ""
    @State private var directories: [WorkspaceDirectory] = []
    @State private var currentBrowse: BrowseDirectoryResponse?
    @State private var isBrowsing = false
    @State private var browseError: String?

    init(manager: MultiHostManager) {
        self.manager = manager
        let initialHost = manager.onlineHostIds.first ?? manager.hosts.first?.id ?? ""
        _selectedHostId = State(initialValue: initialHost)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Host", selection: $selectedHostId) {
                    ForEach(manager.hosts) { host in
                        Text("\(host.displayName)\(manager.hostStates[host.id]?.isConnected == true ? "" : " (Offline)")")
                            .tag(host.id)
                    }
                }

                TextField("Workspace Name", text: $displayName)

                Section("Selected Directories (\(directories.count))") {
                    if directories.isEmpty {
                        Text("Pick at least one directory below.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(directories) { dir in
                            HStack {
                                Text(dir.normalizedPath)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    directories.removeAll(where: { $0.id == dir.id })
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Section("Browse Remote Directories") {
                    if isBrowsing {
                        ProgressView("Loading directories...")
                    } else if let browseError {
                        Text(browseError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if let browse = currentBrowse {
                        HStack {
                            Text(browse.currentPath)
                                .font(.caption2.monospaced())
                                .lineLimit(1)
                            Spacer()
                            if let parent = browse.parentPath {
                                Button("Up") {
                                    Task { await loadBrowse(path: parent) }
                                }
                                .controlSize(.mini)
                            }
                            Button("Add Current") {
                                addDirectory(browse.currentPath)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }

                        ForEach(browse.entries) { entry in
                            HStack {
                                Button {
                                    Task { await loadBrowse(path: entry.path) }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: entry.isGitRepo ? "folder.fill.badge.gearshape" : "folder.fill")
                                            .foregroundStyle(entry.isGitRepo ? .teal : .accentColor)
                                        Text(entry.name)
                                            .foregroundStyle(.primary)
                                        if let branch = entry.currentBranch {
                                            Text(branch)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                Button {
                                    addDirectory(entry.path)
                                } label: {
                                    Image(systemName: directories.contains(where: { $0.normalizedPath == entry.path }) ? "checkmark.circle.fill" : "plus.circle")
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Workspace")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveWorkspace()
                    }
                    .disabled(directories.isEmpty || selectedHostId.isEmpty)
                }
            }
            .task(id: selectedHostId) {
                await loadBrowse(path: nil)
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 460)
        #endif
    }

    private func loadBrowse(path: String?) async {
        guard let conn = manager.connection(for: selectedHostId) else {
            browseError = "Selected host is offline."
            currentBrowse = nil
            return
        }
        isBrowsing = true
        browseError = nil
        do {
            currentBrowse = try await conn.browseDirectory(path: path)
        } catch {
            browseError = error.localizedDescription
        }
        isBrowsing = false
    }

    private func addDirectory(_ path: String) {
        let normalized = WorkspaceDirectory.normalizePath(path)
        guard !directories.contains(where: { $0.normalizedPath == normalized }) else { return }
        directories.append(WorkspaceDirectory(path: normalized))
        if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            displayName = URL(fileURLWithPath: normalized).lastPathComponent
        }
    }

    private func saveWorkspace() {
        let finalName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (directories.first?.displayLabel ?? "Workspace")
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = WorkspaceRecord(
            hostId: selectedHostId,
            displayName: finalName,
            directories: directories
        )
        try? manager.upsertWorkspace(record)
        dismiss()
    }
}
