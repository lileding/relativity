import RelativityCore
import SwiftUI

struct AddWorkspaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager
    let preferredHostId: String?
    let editingWorkspace: WorkspaceRecord?

    @State private var selectedHostId: String
    @State private var selectedAccentColor: HostAccentColor
    @State private var workspaceName: String = ""
    @State private var lastAutoSuggestedName: String = ""
    @State private var hasCustomName: Bool = false
    @State private var isApplyingAutoName: Bool = false

    @State private var directories: [WorkspaceDirectory] = []
    @State private var currentBrowse: BrowseDirectoryResponse?
    @State private var isBrowsing: Bool = false
    @State private var browseError: String?
    @State private var saveError: String?
    @State private var activeRequestId: Int = 0

    @State private var filterQuery: String = ""
    @State private var isEditingPath: Bool = false
    @State private var jumpPathDraft: String = ""
    @State private var isSelectionExpanded: Bool = false

    @FocusState private var focusedField: SheetField?

    private enum SheetField: Hashable {
        case name
        case jumpPath
        case filter
    }

    init(
        manager: MultiHostManager,
        preferredHostId: String? = nil,
        editingWorkspace: WorkspaceRecord? = nil
    ) {
        self.manager = manager
        self.preferredHostId = preferredHostId
        self.editingWorkspace = editingWorkspace

        if let editingWorkspace {
            _selectedHostId = State(initialValue: editingWorkspace.hostId)
            _selectedAccentColor = State(initialValue: editingWorkspace.accentColor)
            _workspaceName = State(initialValue: editingWorkspace.displayName)
            _lastAutoSuggestedName = State(initialValue: editingWorkspace.displayName)
            _hasCustomName = State(initialValue: true)
            _directories = State(initialValue: editingWorkspace.directories)
            _isSelectionExpanded = State(initialValue: true)
        } else {
            let initialHost: String = {
                if let preferredHostId,
                   manager.hosts.contains(where: { $0.id == preferredHostId }),
                   manager.hostStates[preferredHostId]?.isConnected == true {
                    return preferredHostId
                }
                if let firstOnline = manager.hosts.first(where: {
                    manager.hostStates[$0.id]?.isConnected == true
                })?.id {
                    return firstOnline
                }
                return preferredHostId ?? manager.hosts.first?.id ?? ""
            }()
            _selectedHostId = State(initialValue: initialHost)
            _selectedAccentColor = State(initialValue: manager.host(for: initialHost)?.accentColor ?? .blue)
        }
    }

    private var isEditing: Bool {
        editingWorkspace != nil
    }

    private var initialBrowsePath: String? {
        guard let primary = editingWorkspace?.primaryPath else { return nil }
        let parent = URL(fileURLWithPath: primary).deletingLastPathComponent().path
        return parent.isEmpty ? primary : parent
    }

    private var selectedHost: HostProfile? {
        manager.host(for: selectedHostId)
    }

    private var selectedHostState: HostConnectionState {
        manager.hostStates[selectedHostId] ?? .disconnected
    }

    private var isSelectedHostOnline: Bool {
        selectedHostState.isConnected
    }

    private var filteredEntries: [BrowseDirectoryEntry] {
        guard let entries = currentBrowse?.entries else { return [] }
        let query = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var canCreate: Bool {
        if isEditing {
            return !directories.isEmpty
                && !workspaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return selectedHost != nil && isSelectedHostOnline && !directories.isEmpty
    }

    var body: some View {
        #if os(macOS)
        macContent
            .frame(minWidth: 600, idealWidth: 660, minHeight: 540, idealHeight: 640)
            .relativitySheetSurface(focused: true)
            .task(id: selectedHostId) {
                let loaded = await loadBrowse(path: initialBrowsePath, clearFilterOnSuccess: false)
                if !loaded && initialBrowsePath != nil && isSelectedHostOnline {
                    await loadBrowse(path: nil, clearFilterOnSuccess: false)
                }
            }
        #else
        iosContent
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .task(id: selectedHostId) {
                let loaded = await loadBrowse(path: initialBrowsePath, clearFilterOnSuccess: false)
                if !loaded && initialBrowsePath != nil && isSelectedHostOnline {
                    await loadBrowse(path: nil, clearFilterOnSuccess: false)
                }
            }
        #endif
    }

    // MARK: - macOS Layout

    #if os(macOS)
    private var macContent: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selectedAccentColor.swiftUIColor.opacity(0.18))
                            .frame(width: 36, height: 36)
                        Image(systemName: editingWorkspace?.icon ?? "folder.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(selectedAccentColor.swiftUIColor)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(isEditing ? "Edit Workspace" : "Add Workspace")
                            .font(.system(size: 18, weight: .semibold))
                        Text("Syncs across macOS and iOS via relativityd")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    hostPickerControl
                }

                workspaceNameField

                if isEditing || !directories.isEmpty {
                    editableDirectoriesSection
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            browserCanvas
                .padding(.horizontal, 20)
                .frame(maxHeight: .infinity)

            Spacer().frame(height: 12)

            if let saveError {
                errorBanner(saveError)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            Divider()

            HStack(spacing: 10) {
                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .relativityGlassButton(prominent: false)

                Button(isEditing ? "Save Changes" : "Create Workspace") {
                    saveWorkspace()
                }
                .relativityGlassButton(prominent: true)
                .disabled(!canCreate)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
        }
        .onExitCommand {
            if isEditingPath {
                isEditingPath = false
            } else {
                dismiss()
            }
        }
        .onChange(of: focusedField) { oldValue, newValue in
            if oldValue == .name && newValue != .name {
                resumeSuggestedNameIfEmpty()
            }
        }
    }
    #endif

    // MARK: - iOS Layout

    #if os(iOS)
    private var iosContent: some View {
        NavigationStack {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(selectedAccentColor.swiftUIColor.opacity(0.18))
                                .frame(width: 34, height: 34)
                            Image(systemName: editingWorkspace?.icon ?? "folder.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(selectedAccentColor.swiftUIColor)
                        }
                        hostPickerControl
                        Spacer(minLength: 0)
                    }
                    workspaceNameField
                    if isEditing {
                        editableDirectoriesSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                browserCanvas
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
            }
            .navigationTitle(isEditing ? "Edit Workspace" : "Add Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 10) {
                    Divider()

                    if !isEditing {
                        if !directories.isEmpty {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isSelectionExpanded.toggle()
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(Color.accentColor)
                                    Text("\(directories.count) \(directories.count == 1 ? "folder" : "folders") selected")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if let primary = directories.first {
                                        Text("(\(chipLabel(for: primary)) primary)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: isSelectionExpanded ? "chevron.down" : "chevron.up")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 34)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if isSelectionExpanded {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(Array(directories.enumerated()), id: \.element.id) { idx, dir in
                                            selectedChip(dir: dir, index: idx)
                                        }
                                    }
                                }
                            }
                        } else {
                            Text("Add a folder to create this workspace.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if let saveError {
                        errorBanner(saveError)
                    }

                    Button {
                        saveWorkspace()
                    } label: {
                        Text(isEditing ? "Save Changes" : "Create Workspace")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                    }
                    .relativityGlassButton(prominent: true)
                    .disabled(!canCreate)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
        }
        .onChange(of: focusedField) { oldValue, newValue in
            if oldValue == .name && newValue != .name {
                resumeSuggestedNameIfEmpty()
            }
        }
    }
    #endif

    // MARK: - Header Controls

    @ViewBuilder
    private var hostPickerControl: some View {
        let hostTitle = selectedHost?.displayName ?? "No Host"
        let pillLabel = HStack(spacing: 7) {
            Circle()
                .fill(selectedHost != nil ? selectedHostState.statusColor : .gray)
                .frame(width: 7, height: 7)
            Text(hostTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if selectedHost != nil && !isSelectedHostOnline {
                Text("(\(selectedHostState.shortLabel))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !isEditing {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .frame(height: 32)
        #endif
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .relativityGlassCard(cornerRadius: 16, interactive: !isEditing)

        if isEditing {
            pillLabel
        } else {
            #if os(macOS)
            MacAnchoredMenuButton(placement: .belowLeading, items: {
                manager.hosts.map { host in
                    let st = manager.hostStates[host.id] ?? .disconnected
                    return .action(
                        title: "\(host.displayName) — \(st.shortLabel)",
                        symbol: st.isConnected ? "circle.fill" : "circle",
                        isSelected: host.id == selectedHostId,
                        isEnabled: st.isConnected
                    ) {
                        switchHost(to: host.id)
                    }
                }
            }) {
                pillLabel
            }
            .disabled(manager.hosts.isEmpty)
            #else
            Menu {
                ForEach(manager.hosts) { host in
                    let st = manager.hostStates[host.id] ?? .disconnected
                    Button {
                        switchHost(to: host.id)
                    } label: {
                        HStack {
                            Text("\(host.displayName) — \(st.shortLabel)")
                            if host.id == selectedHostId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .disabled(!st.isConnected)
                }
            } label: {
                pillLabel
            }
            .buttonStyle(.plain)
            .disabled(manager.hosts.isEmpty)
            #endif
        }
    }

    private var workspaceNameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Workspace name & accent")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                TextField("Name this workspace", text: $workspaceName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focusedField, equals: .name)
                    .padding(.horizontal, 12)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #else
                    .frame(height: 34)
                    #endif
                    .background(
                        Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.75)
                    )
                    .onChange(of: workspaceName) { _, newValue in
                        guard !isApplyingAutoName else { return }
                        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty {
                            hasCustomName = false
                        } else if newValue != lastAutoSuggestedName {
                            hasCustomName = true
                        }
                    }

                HStack(spacing: 6) {
                    ForEach(HostAccentColor.allCases, id: \.self) { color in
                        Button {
                            selectedAccentColor = color
                        } label: {
                            Circle()
                                .fill(color.swiftUIColor)
                                #if os(iOS)
                                .frame(width: 20, height: 20)
                                #else
                                .frame(width: 16, height: 16)
                                #endif
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.white.opacity(0.9), lineWidth: selectedAccentColor == color ? 2 : 0)
                                )
                                .scaleEffect(selectedAccentColor == color ? 1.18 : 1.0)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(color.rawValue)
                    }
                }
            }
        }
    }

    // MARK: - Remote Browser Canvas

    private var browserCanvas: some View {
        VStack(spacing: 0) {
            pathBarSection
            Divider()
            filterBarSection
            Divider()

            if let currentBrowse, let browseError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(browseError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Retry") {
                        Task { await loadBrowse(path: isEditingPath ? jumpPathDraft : currentBrowse.currentPath, clearFilterOnSuccess: false) }
                    }
                    .controlSize(.small)
                    .relativityGlassButton(prominent: false)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
                Divider()
            }

            directoryListBody
        }
        .background(
            Color.primary.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var pathBarSection: some View {
        if isEditingPath {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("/path/to/directory", text: $jumpPathDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($focusedField, equals: .jumpPath)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .onSubmit {
                        jumpToDraftPath()
                    }

                Button("Go") {
                    jumpToDraftPath()
                }
                .controlSize(.small)
                .relativityGlassButton(prominent: true)
                .disabled(jumpPathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isSelectedHostOnline)

                Button("Cancel") {
                    isEditingPath = false
                }
                .controlSize(.small)
                .relativityGlassButton(prominent: false)
            }
            .padding(.horizontal, 12)
            #if os(iOS)
            .frame(minHeight: 46)
            #else
            .frame(height: 40)
            #endif
        } else {
            let pathText = currentBrowse?.currentPath ?? "~"
            let currentNormalized = currentBrowse.map { WorkspaceDirectory.normalizePath($0.currentPath) }
            let isCurrentAdded = currentNormalized.map { norm in
                directories.contains(where: { $0.normalizedPath == norm })
            } ?? false

            #if os(iOS)
            VStack(alignment: .leading, spacing: 8) {
                breadcrumbStrip(for: pathText)
                HStack(spacing: 8) {
                    jumpToPathButton
                    Spacer()
                    if let currentPath = currentBrowse?.currentPath {
                        addCurrentFolderButton(path: currentPath, isAdded: isCurrentAdded)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            #else
            HStack(spacing: 8) {
                breadcrumbStrip(for: pathText)
                    .frame(maxWidth: .infinity, alignment: .leading)

                jumpToPathButton

                if let currentPath = currentBrowse?.currentPath {
                    addCurrentFolderButton(path: currentPath, isAdded: isCurrentAdded)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            #endif
        }
    }

    @ViewBuilder
    private func breadcrumbStrip(for rawPath: String) -> some View {
        let segments = BreadcrumbSegment.build(from: rawPath)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if segments.count > 4 {
                    breadcrumbButton(segment: segments[0], isLast: false)
                    chevronSeparator
                    Menu {
                        ForEach(segments[1..<(segments.count - 2)]) { seg in
                            Button(seg.title) {
                                Task { await loadBrowse(path: seg.path, clearFilterOnSuccess: true) }
                            }
                        }
                    } label: {
                        Text("…")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    chevronSeparator
                    breadcrumbButton(segment: segments[segments.count - 2], isLast: false)
                    chevronSeparator
                    breadcrumbButton(segment: segments[segments.count - 1], isLast: true)
                } else {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { idx, seg in
                        if idx > 0 {
                            chevronSeparator
                        }
                        breadcrumbButton(segment: seg, isLast: idx == segments.count - 1)
                    }
                }
            }
        }
        .disabled(!isSelectedHostOnline)
    }

    private func breadcrumbButton(segment: BreadcrumbSegment, isLast: Bool) -> some View {
        Button {
            Task { await loadBrowse(path: segment.path, clearFilterOnSuccess: true) }
        } label: {
            Text(segment.title)
                .font(.system(size: 12, weight: isLast ? .semibold : .regular))
                .foregroundStyle(isLast ? .primary : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isLast ? Color.primary.opacity(0.07) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private var chevronSeparator: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
    }

    private var jumpToPathButton: some View {
        Button {
            jumpPathDraft = currentBrowse?.currentPath ?? ""
            isEditingPath = true
            DispatchQueue.main.async {
                focusedField = .jumpPath
            }
        } label: {
            Label("Jump to Path", systemImage: "arrow.turn.down.right")
                .font(.system(size: 11, weight: .medium))
        }
        .controlSize(.small)
        .relativityGlassButton(prominent: false)
        .keyboardShortcut("g", modifiers: [.command, .shift])
        .disabled(!isSelectedHostOnline)
        .help("Jump to Path (Cmd+Shift+G)")
    }

    private func addCurrentFolderButton(path: String, isAdded: Bool) -> some View {
        Button {
            toggleDirectory(path)
        } label: {
            Label(
                isAdded ? "Added" : "Add Current Folder",
                systemImage: isAdded ? "checkmark" : "plus"
            )
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isAdded ? Color.green : Color.accentColor)
        }
        .controlSize(.small)
        .relativityGlassButton(prominent: false)
    }

    private var filterBarSection: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            TextField("Filter folders", text: $filterQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($focusedField, equals: .filter)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()

            if isBrowsing && currentBrowse != nil {
                ProgressView()
                    .controlSize(.small)
            }

            if !filterQuery.isEmpty {
                Button {
                    filterQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear folder filter")
            }
        }
        .padding(.horizontal, 12)
        #if os(iOS)
        .frame(minHeight: 42)
        #else
        .frame(height: 34)
        #endif
    }

    @ViewBuilder
    private var directoryListBody: some View {
        if manager.hosts.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("No hosts paired yet.")
                    .font(.subheadline.weight(.medium))
                Text("Pair a host running relativityd first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if !isSelectedHostOnline && currentBrowse == nil {
            VStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("\(selectedHost?.displayName ?? "Selected host") is offline")
                    .font(.subheadline.weight(.medium))
                Text(selectedHostState.shortLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Retry") {
                    Task { await loadBrowse(path: nil, clearFilterOnSuccess: false) }
                }
                .controlSize(.small)
                .relativityGlassButton(prominent: false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if isBrowsing && currentBrowse == nil {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading remote folders...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if let browseError, currentBrowse == nil {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text(browseError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Retry") {
                    Task { await loadBrowse(path: isEditingPath ? jumpPathDraft : nil, clearFilterOnSuccess: false) }
                }
                .controlSize(.small)
                .relativityGlassButton(prominent: false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if filteredEntries.isEmpty {
            let trimmedFilter = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(spacing: 8) {
                Image(systemName: trimmedFilter.isEmpty ? "folder" : "line.3.horizontal.decrease.circle")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                if trimmedFilter.isEmpty {
                    Text("No folders here")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text("No matches for \"\(trimmedFilter)\"")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Button("Clear Filter") {
                        filterQuery = ""
                    }
                    .controlSize(.small)
                    .relativityGlassButton(prominent: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredEntries) { entry in
                        let isAdded = directories.contains {
                            $0.normalizedPath == WorkspaceDirectory.normalizePath(entry.path)
                        }
                        FolderBrowserRow(
                            entry: entry,
                            isAdded: isAdded,
                            onBrowse: {
                                Task { await loadBrowse(path: entry.path, clearFilterOnSuccess: true) }
                            },
                            onToggleAdd: {
                                toggleDirectory(entry.path)
                            }
                        )
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Selected Directories Strip & Editable Order

    private var editableDirectoriesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Directories (\(directories.count))")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("First directory is primary")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            if directories.isEmpty {
                Text("Add at least one folder below to save this workspace.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 0) {
                        ForEach(Array(directories.enumerated()), id: \.element.id) { idx, dir in
                            if idx > 0 {
                                Divider().opacity(0.4)
                            }
                            HStack(spacing: 8) {
                                #if os(macOS)
                                Image(systemName: "line.3.horizontal")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.tertiary)
                                #endif

                                Button {
                                    promoteDirectoryToPrimary(dir)
                                } label: {
                                    Image(systemName: idx == 0 ? "star.fill" : "star")
                                        .font(.system(size: 11))
                                        .foregroundStyle(idx == 0 ? Color.accentColor : Color.secondary)
                                        .frame(width: 16, height: 16)
                                }
                                .buttonStyle(.plain)
                                .disabled(idx == 0)

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(chipLabel(for: dir))
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                        if idx == 0 {
                                            Text("Primary")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                        }
                                        if dir.normalizedPath.contains(".wt") || dir.normalizedPath.contains("worktree") {
                                            Text("worktree")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(.blue)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.blue.opacity(0.12), in: Capsule())
                                        }
                                    }
                                    Text(dir.normalizedPath)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 6)

                                Button {
                                    moveDirectoryUp(at: idx)
                                } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 11, weight: .medium))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(idx == 0 ? Color.secondary.opacity(0.35) : Color.secondary)
                                .disabled(idx == 0)
                                .accessibilityLabel("Move \(dir.displayLabel) up")

                                Button {
                                    moveDirectoryDown(at: idx)
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 11, weight: .medium))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(idx + 1 >= directories.count ? Color.secondary.opacity(0.35) : Color.secondary)
                                .disabled(idx + 1 >= directories.count)
                                .accessibilityLabel("Move \(dir.displayLabel) down")

                                Button {
                                    removeDirectory(dir)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Remove \(dir.displayLabel)")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(idx == 0 ? Color.accentColor.opacity(0.07) : Color.clear)
                            .draggable(dir.id)
                            .dropDestination(for: String.self) { items, _ in
                                guard let draggedId = items.first,
                                      let fromIdx = directories.firstIndex(where: { $0.id == draggedId }),
                                      fromIdx != idx else {
                                    return false
                                }
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    let moved = directories.remove(at: fromIdx)
                                    directories.insert(moved, at: idx)
                                    syncAutoNameIfNeeded()
                                }
                                return true
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
                .background(
                    Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
                )
            }
        }
    }

    @ViewBuilder
    private var macSelectionStrip: some View {
        if directories.isEmpty {
            Text("Add a folder to create this workspace.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(directories.enumerated()), id: \.element.id) { idx, dir in
                        selectedChip(dir: dir, index: idx)
                    }
                }
            }
        }
    }

    private func selectedChip(dir: WorkspaceDirectory, index: Int) -> some View {
        let isPrimary = (index == 0)
        let title = chipLabel(for: dir)

        return HStack(spacing: 6) {
            Button {
                if !isPrimary {
                    promoteDirectoryToPrimary(dir)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isPrimary ? "star.fill" : "folder.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(isPrimary ? Color.accentColor : Color.secondary)

                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)

                    if isPrimary {
                        Text("Primary")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                }
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .help(isPrimary ? "\(dir.normalizedPath) (Primary)" : "Make \(title) primary")
            #endif
            .contextMenu {
                if !isPrimary {
                    Button("Make Primary") {
                        promoteDirectoryToPrimary(dir)
                    }
                }
                Button("Remove", role: .destructive) {
                    removeDirectory(dir)
                }
            }

            Button {
                removeDirectory(dir)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(title) from workspace")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(isPrimary ? 0.09 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isPrimary ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.10), lineWidth: 0.75)
        )
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
            Spacer()
        }
        .padding(10)
        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Actions & State Rules

    private func switchHost(to newHostId: String) {
        guard newHostId != selectedHostId else { return }
        activeRequestId += 1
        directories.removeAll()
        if !hasCustomName {
            applyAutoSuggestedName("")
        }
        currentBrowse = nil
        filterQuery = ""
        isEditingPath = false
        jumpPathDraft = ""
        browseError = nil
        saveError = nil
        selectedHostId = newHostId
    }

    private func jumpToDraftPath() {
        let trimmed = jumpPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            let ok = await loadBrowse(path: trimmed, clearFilterOnSuccess: true)
            if ok {
                isEditingPath = false
            }
        }
    }

    @discardableResult
    private func loadBrowse(path: String?, clearFilterOnSuccess: Bool) async -> Bool {
        let targetHostId = selectedHostId
        activeRequestId += 1
        let requestId = activeRequestId

        guard let conn = manager.connection(for: targetHostId),
              manager.hostStates[targetHostId]?.isConnected == true else {
            isBrowsing = false
            browseError = "Selected host is offline."
            return false
        }

        isBrowsing = true
        browseError = nil

        do {
            let result = try await conn.browseDirectory(path: path)
            guard requestId == activeRequestId && targetHostId == selectedHostId else {
                return false
            }
            currentBrowse = result
            isBrowsing = false
            browseError = nil
            if clearFilterOnSuccess {
                filterQuery = ""
            }
            return true
        } catch {
            guard requestId == activeRequestId && targetHostId == selectedHostId else {
                return false
            }
            isBrowsing = false
            browseError = error.localizedDescription
            return false
        }
    }

    private func toggleDirectory(_ path: String) {
        let normalized = WorkspaceDirectory.normalizePath(path)
        if let existingIdx = directories.firstIndex(where: { $0.normalizedPath == normalized }) {
            directories.remove(at: existingIdx)
        } else {
            directories.append(WorkspaceDirectory(path: normalized))
        }
        syncAutoNameIfNeeded()
    }

    private func promoteDirectoryToPrimary(_ dir: WorkspaceDirectory) {
        let normalized = dir.normalizedPath
        guard let idx = directories.firstIndex(where: { $0.normalizedPath == normalized }),
              idx > 0 else { return }
        let moved = directories.remove(at: idx)
        directories.insert(moved, at: 0)
        syncAutoNameIfNeeded()
    }

    private func moveDirectoryUp(at index: Int) {
        guard index > 0, index < directories.count else { return }
        directories.swapAt(index, index - 1)
    }

    private func moveDirectoryDown(at index: Int) {
        guard index >= 0, index + 1 < directories.count else { return }
        directories.swapAt(index, index + 1)
    }

    private func removeDirectory(_ dir: WorkspaceDirectory) {
        directories.removeAll(where: { $0.normalizedPath == dir.normalizedPath })
        syncAutoSuggestedAfterRemoval()
    }

    private func syncAutoSuggestedAfterRemoval() {
        syncAutoNameIfNeeded()
    }

    private func syncAutoNameIfNeeded() {
        guard !hasCustomName else { return }
        let suggested = suggestedName(for: directories.first)
        applyAutoSuggestedName(suggested)
    }

    private func resumeSuggestedNameIfEmpty() {
        guard !isEditing else { return }
        if workspaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hasCustomName = false
            syncAutoNameIfNeeded()
        }
    }

    private func applyAutoSuggestedName(_ suggested: String) {
        isApplyingAutoName = true
        lastAutoSuggestedName = suggested
        workspaceName = suggested
        isApplyingAutoName = false
    }

    private func suggestedName(for directory: WorkspaceDirectory?) -> String {
        guard let directory else { return "" }
        if directory.normalizedPath == "/" {
            return "Workspace"
        }
        let label = directory.displayLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "Workspace" : label
    }

    private func chipLabel(for dir: WorkspaceDirectory) -> String {
        let base = dir.normalizedPath == "/" ? "/" : dir.displayLabel
        let duplicates = directories.filter {
            ($0.normalizedPath == "/" ? "/" : $0.displayLabel) == base
        }
        guard duplicates.count > 1 else { return base }
        let parent = URL(fileURLWithPath: dir.normalizedPath).deletingLastPathComponent().lastPathComponent
        if parent.isEmpty || parent == "/" {
            return dir.normalizedPath
        }
        return "\(parent)/\(base)"
    }

    private func saveWorkspace() {
        guard canCreate else { return }
        if !isEditing {
            resumeSuggestedNameIfEmpty()
        }

        let trimmed = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = suggestedName(for: directories.first)
        let finalName = trimmed.isEmpty ? (fallback.isEmpty ? "Workspace" : fallback) : trimmed

        do {
            if let existing = editingWorkspace {
                try manager.updateWorkspace(
                    id: existing.id,
                    displayName: finalName,
                    directories: directories,
                    accentColor: selectedAccentColor
                )
            } else {
                let record = WorkspaceRecord(
                    hostId: selectedHostId,
                    displayName: finalName,
                    directories: directories,
                    accentColor: selectedAccentColor
                )
                try manager.upsertWorkspace(record)
            }
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

private struct FolderBrowserRow: View {
    let entry: BrowseDirectoryEntry
    let isAdded: Bool
    let onBrowse: () -> Void
    let onToggleAdd: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onBrowse) {
                HStack(spacing: 10) {
                    Image(systemName: entry.isGitRepo ? "folder.fill.badge.gearshape" : "folder.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(entry.isGitRepo ? Color.teal : Color.secondary)
                        .frame(width: 20)

                    Text(entry.name)
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let branch = entry.currentBranch, !branch.isEmpty {
                        Text(branch)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                #if os(iOS)
                .frame(minHeight: 50)
                #else
                .frame(minHeight: 36)
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleAdd) {
                HStack(spacing: 4) {
                    Image(systemName: isAdded ? "checkmark" : "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text(isAdded ? "Added" : "Add")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(isAdded ? Color.green : Color.primary)
                .padding(.horizontal, 10)
                #if os(iOS)
                .frame(minHeight: 34)
                #else
                .frame(height: 24)
                #endif
                .background(
                    Capsule().fill(isAdded ? Color.green.opacity(0.14) : Color.primary.opacity(0.07))
                )
                .overlay(
                    Capsule().strokeBorder(
                        isAdded ? Color.green.opacity(0.35) : Color.primary.opacity(0.10),
                        lineWidth: 0.75
                    )
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isAdded ? "Remove \(entry.name) from workspace" : "Add \(entry.name) to workspace")
        }
        .padding(.horizontal, 12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.055) : Color.clear)
                .padding(.horizontal, 4)
        )
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
    }
}

private struct BreadcrumbSegment: Identifiable {
    let id: String
    let title: String
    let path: String

    static func build(from rawPath: String) -> [BreadcrumbSegment] {
        let normalized = WorkspaceDirectory.normalizePath(rawPath)
        if normalized.isEmpty || normalized == "/" {
            return [BreadcrumbSegment(id: "/", title: "/", path: "/")]
        }
        let parts = normalized.split(separator: "/").map(String.init)
        var result: [BreadcrumbSegment] = [
            BreadcrumbSegment(id: "/", title: "/", path: "/")
        ]
        var prefix = ""
        for part in parts {
            prefix += "/\(part)"
            result.append(BreadcrumbSegment(id: prefix, title: part, path: prefix))
        }
        return result
    }
}
