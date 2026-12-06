import RelativityCore
import SwiftUI

struct DiffInspectorView: View {
    let manager: MultiHostManager
    let scopedSessionId: ScopedSessionID
    let cwd: String

    @State private var diffResponse: GitDiffResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var parsedFiles: [DiffFile] {
        guard let diff = diffResponse?.diff, !diff.isEmpty else { return [] }
        return DiffParser.parse(diff)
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
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let status = diffResponse?.status,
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
                                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }

                        ForEach(parsedFiles) { file in
                            DiffFileCard(file: file)
                        }
                    }
                    .padding()
                }
            }
        }
        .navigationTitle(diffResponse?.branch.map { "Diff (\($0))" } ?? "Git Diff")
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
            await refresh()
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(file.displayPath)
                    .font(.caption.monospaced().weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text("+\(file.additionsCount)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.green)
                Text("-\(file.deletionsCount)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.red)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.06))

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
                            .padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(background(for: line.kind))
                        }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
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
        case .addition: return .green.opacity(0.1)
        case .deletion: return .red.opacity(0.1)
        case .context, .header: return .clear
        }
    }
}
