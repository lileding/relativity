import RelativityCore
import SwiftUI

struct ComposerBarView: View {
    let manager: MultiHostManager
    let scopedId: ScopedSessionID
    let summary: SessionSummary?

    @State private var draftText: String = ""
    @State private var isSending = false
    @State private var errorText: String?

    private var isRunning: Bool {
        summary?.runState == .running || summary?.runState == .waitingApproval
    }

    private var isHostOnline: Bool {
        manager.hostStates[scopedId.hostId]?.isConnected == true
    }

    private var commands: [AvailableCommand] {
        manager.availableCommands[scopedId] ?? []
    }

    private var matchingCommands: [AvailableCommand] {
        guard draftText.hasPrefix("/") && !draftText.contains(" ") && !draftText.contains("\n") else {
            return []
        }
        let prefix = String(draftText.dropFirst()).lowercased()
        if prefix.isEmpty {
            return Array(commands.prefix(6))
        }
        return Array(commands.filter { $0.name.lowercased().contains(prefix) }.prefix(6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !matchingCommands.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(matchingCommands) { cmd in
                            Button {
                                draftText = "/\(cmd.name) "
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("/\(cmd.name)")
                                        .font(.caption.monospaced().weight(.semibold))
                                    if let desc = cmd.description {
                                        Text(desc)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let options = summary?.configOptions, !options.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(options) { opt in
                            Menu {
                                ForEach(opt.options) { choice in
                                    Button {
                                        selectOption(configId: opt.id, value: choice.value)
                                    } label: {
                                        HStack {
                                            Text(choice.name)
                                            if choice.value == opt.currentValue {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            } label: {
                                let activeLabel = opt.options.first(where: { $0.value == opt.currentValue })?.name ?? opt.currentValue
                                HStack(spacing: 4) {
                                    #if os(macOS)
                                    Text(opt.name + ":")
                                        .foregroundStyle(.secondary)
                                    #endif
                                    Text(activeLabel)
                                        .fontWeight(.medium)
                                        .foregroundStyle(.primary)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                #if os(iOS)
                                .padding(.horizontal, 9)
                                #else
                                .padding(.horizontal, 10)
                                #endif
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                            }
                            .tint(.primary)
                            .disabled(!isHostOnline)
                        }

                        if let usage = manager.contextUsage[scopedId], usage.size > 0 {
                            let pct = Int((Double(usage.used) / Double(usage.size)) * 100)
                            Text("\(pct)% ctx")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                        }
                    }
                }
            }

            if let errorText {
                Text(errorText)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    isRunning ? "Steer current turn..." : "Message \(summary?.harnessId ?? "agent") (type / for commands)...",
                    text: $draftText,
                    axis: .vertical
                )
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                .disabled(!isHostOnline)
                .onSubmit {
                    #if os(macOS)
                    sendPrompt()
                    #endif
                }

                if isRunning {
                    Button {
                        cancelTurn()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel current turn (Cmd+.)")
                }

                Button {
                    sendPrompt()
                } label: {
                    Image(systemName: isRunning ? "arrow.triangle.turn.up.right.circle.fill" : "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(isRunning ? Color.orange : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(!isHostOnline || draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func sendPrompt() {
        let prompt = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        draftText = ""
        errorText = nil
        isSending = true
        Task {
            do {
                try await manager.sendPrompt(to: scopedId, text: prompt)
            } catch {
                errorText = error.localizedDescription
            }
            isSending = false
        }
    }

    private func cancelTurn() {
        Task {
            try? await manager.cancelSession(scopedId)
        }
    }

    private func selectOption(configId: String, value: String) {
        Task {
            do {
                try await manager.setConfigOption(on: scopedId, configId: configId, value: value)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
