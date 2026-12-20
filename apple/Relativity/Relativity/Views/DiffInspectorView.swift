import RelativityCore
import SwiftUI

struct DiffInspectorView: View {
    let manager: MultiHostManager
    let scopedSessionId: ScopedSessionID
    let cwd: String

    @State private var diffResponse: GitDiffResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selectedFileId: String? = nil
    @State private var copiedFileId: String? = nil

    private var parsedFiles: [DiffFile] {
        guard let diff = diffResponse?.diff, !diff.isEmpty else { return [] }
        return DiffParser.parse(diff)
    }

    private var totalAdditions: Int {
        parsedFiles.reduce(0) { $0 + $1.additionsCount }
    }

    private var totalDeletions: Int {
        parsedFiles.reduce(0) { $0 + $1.deletionsCount }
    }

    private var displayedFiles: [DiffFile] {
        if let selectedFileId,
           let match = parsedFiles.first(where: { $0.id == selectedFileId }) {
            return [match]
        }
        return parsedFiles
    }

    var body: some View {
        Group {
            if isLoading && diffResponse == nil {
                ProgressView("Loading git diff...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                ContentUnavailableView(
                    "Diff Unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else if let diffResponse, !diffResponse.isGitRepo {
                ContentUnavailableView(
                    "Not a Git Repository",
                    systemImage: "folder",
                    description: Text(cwd)
                )
            } else if parsedFiles.isEmpty && (diffResponse?.status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                ContentUnavailableView(
                    "Working Tree Clean",
                    systemImage: "checkmark.circle",
                    description: Text("No uncommitted changes in \(cwd)")
                )
            } else {
                VStack(spacing: 0) {
                    summaryHeaderBar

                    Divider()

                    if parsedFiles.count > 1 {
                        fileSelectorStrip
                        Divider()
                    }

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if selectedFileId == nil,
                               let status = diffResponse?.status,
                               !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Git Status")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(status.trimmingCharacters(in: .newlines))
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                            }

                            ForEach(displayedFiles) { file in
                                DiffFileCard(
                                    file: file,
                                    isCopied: copiedFileId == file.id,
                                    onCopyPath: {
                                        PlatformClipboard.copy(file.displayPath)
                                        copiedFileId = file.id
                                        Task {
                                            try? await Task.sleep(for: .seconds(1.5))
                                            if copiedFileId == file.id {
                                                copiedFileId = nil
                                            }
                                        }
                                    }
                                )
                            }
                        }
                        .padding()
                    }
                    #if os(macOS)
                    .relativityAutomaticScrollEdges(.top)
                    .relativitySoftScrollEdges(.bottom)
                    #else
                    .relativityAutomaticScrollEdges(.top)
                    #endif
                }
            }
        }
        #if os(iOS)
        .navigationTitle("Changes")
        .navigationBarTitleDisplayMode(.inline)
        #else
        .navigationTitle(diffResponse?.branch.map { "Diff (\($0))" } ?? "Git Diff")
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
        .task(id: scopedSessionId) {
            selectedFileId = nil
            await refresh()
        }
    }

    private var summaryHeaderBar: some View {
        HStack(spacing: 8) {
            if let branch = diffResponse?.branch, !branch.isEmpty {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }

            Spacer()

            Text("+\(totalAdditions)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.green)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.12), in: Capsule())

            Text("-\(totalDeletions)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.red)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.red.opacity(0.12), in: Capsule())

            Text("\(parsedFiles.count) \(parsedFiles.count == 1 ? "file" : "files")")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var fileSelectorStrip: some View {
        #if os(iOS)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    selectedFileId = nil
                } label: {
                    Text("All (\(parsedFiles.count))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selectedFileId == nil ? Color.white : Color.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(selectedFileId == nil ? Color.accentColor : Color.primary.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)

                ForEach(parsedFiles) { file in
                    let isSelected = selectedFileId == file.id
                    Button {
                        selectedFileId = isSelected ? nil : file.id
                    } label: {
                        HStack(spacing: 5) {
                            Text(URL(fileURLWithPath: file.displayPath).lastPathComponent)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium, design: .monospaced))
                            Text("+\(file.additionsCount)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(isSelected ? Color.white.opacity(0.9) : .green)
                        }
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        #else
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 3) {
                Button {
                    selectedFileId = nil
                } label: {
                    HStack {
                        Text("All Changed Files (\(parsedFiles.count))")
                            .font(.system(size: 11.5, weight: selectedFileId == nil ? .semibold : .medium))
                        Spacer()
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(selectedFileId == nil ? Color.accentColor.opacity(0.13) : Color.clear)
                    )
                    .foregroundStyle(selectedFileId == nil ? Color.primary : Color.secondary)
                }
                .buttonStyle(.plain)

                ForEach(parsedFiles) { file in
                    let isSelected = selectedFileId == file.id
                    Button {
                        selectedFileId = isSelected ? nil : file.id
                    } label: {
                        HStack(spacing: 8) {
                            Text(URL(fileURLWithPath: file.displayPath).lastPathComponent)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                .lineLimit(1)
                            Spacer()
                            Text("+\(file.additionsCount)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.green)
                            Text("-\(file.deletionsCount)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.red)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.13) : Color.clear)
                        )
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
        }
        .frame(maxHeight: 145)
        #endif
    }

    private func refresh() async {
        guard let conn = manager.connection(for: scopedSessionId.hostId) else {
            errorMessage = "Host is offline."
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            diffResponse = try await conn.fetchGitDiff(cwd: cwd)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

private struct DiffFileCard: View {
    let file: DiffFile
    let isCopied: Bool
    let onCopyPath: () -> Void
    #if os(iOS)
    @State private var folded = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                #if os(iOS)
                Button {
                    folded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: folded ? "chevron.right" : "chevron.down")
                            .font(.caption.bold())
                        fileSummary
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(folded ? "Collapsed" : "Expanded")
                #else
                fileSummary
                #endif
                Button(action: onCopyPath) {
                    Label(isCopied ? "Copied" : "Path", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .relativityGlassButton(prominent: false)
                .controlSize(.mini)
            }
            .padding(.horizontal, 10)
            #if os(macOS)
            .padding(.vertical, 8)
            #endif
            .background(Color.primary.opacity(0.055))

            #if os(iOS)
            if !folded { lines }
            #else
            lines
            #endif
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var fileSummary: some View {
        Text(file.displayPath)
            .font(.caption.monospaced().weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
        Spacer()
        Text("+\(file.additionsCount)")
            .font(.caption2.monospaced())
            .foregroundStyle(.green)
        Text("-\(file.deletionsCount)")
            .font(.caption2.monospaced())
            .foregroundStyle(.red)
    }

    private var lines: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(file.hunks) { hunk in
                    Text(hunk.header)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.blue.opacity(0.08))

                    ForEach(hunk.lines) { line in
                        HStack(spacing: 8) {
                            Text(line.oldLineNumber.map(String.init) ?? "")
                                .frame(width: 34, alignment: .trailing)
                                .foregroundStyle(.tertiary)
                            Text(line.newLineNumber.map(String.init) ?? "")
                                .frame(width: 34, alignment: .trailing)
                                .foregroundStyle(.tertiary)
                            Text(prefix(for: line.kind) + line.text)
                                .foregroundStyle(foreground(for: line.kind))
                                .textSelection(.enabled)
                        }
                        .font(.system(.caption, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line.kind))
                    }
                }
            }
        }
    }

    private func prefix(for kind: DiffLineKind) -> String {
        switch kind {
        case .addition: return "+"
        case .deletion: return "-"
        case .context: return " "
        case .header: return ""
        }
    }

    private func foreground(for kind: DiffLineKind) -> Color {
        switch kind {
        case .addition: return .green
        case .deletion: return .red
        case .context, .header: return .primary
        }
    }

    private func background(for kind: DiffLineKind) -> Color {
        switch kind {
        case .addition: return .green.opacity(0.11)
        case .deletion: return .red.opacity(0.11)
        case .context, .header: return .clear
        }
    }
}
