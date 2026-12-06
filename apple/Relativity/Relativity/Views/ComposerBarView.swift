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

            if let errorText {
                Text(errorText)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }

            let trimmedDraft = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
            let canSend = isHostOnline && !trimmedDraft.isEmpty && !isSending

            VStack(alignment: .leading, spacing: 8) {
                TextField(
                    isRunning ? "Steer current turn..." : "Message \(summary?.harnessId ?? "agent") (type / for commands)...",
                    text: $draftText,
                    axis: .vertical
                )
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .disabled(!isHostOnline)
                .onSubmit {
                    #if os(macOS)
                    sendPrompt()
                    #endif
                }

                HStack(alignment: .center, spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if let options = summary?.configOptions, !options.isEmpty {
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
                                            Text(activeLabel)
                                                .fontWeight(.medium)
                                                .foregroundStyle(.primary)
                                            Image(systemName: "chevron.down")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                        .font(.caption)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                    }
                                    .menuIndicator(.hidden)
                                    .tint(.primary)
                                    .disabled(!isHostOnline)
                                }
                            }

                            if let usage = manager.contextUsage[scopedId], usage.size > 0 {
                                let pct = Int((Double(usage.used) / Double(usage.size)) * 100)
                                Text("\(pct)% ctx")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                            }
                        }
                    }

                    if isRunning {
                        Button {
                            cancelTurn()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Color.red))
                        }
                        .buttonStyle(.plain)
                        .help("Cancel current turn (Cmd+.)")
                    }

                    Button {
                        sendPrompt()
                    } label: {
                        Image(systemName: isRunning ? "arrow.triangle.turn.up.right" : "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(
                                Circle().fill(
                                    canSend
                                        ? (isRunning ? Color.orange : Color.accentColor)
                                        : Color.primary.opacity(0.12)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .relativityGlassCard(cornerRadius: 20)
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 12)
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
