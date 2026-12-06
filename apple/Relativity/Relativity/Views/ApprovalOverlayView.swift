import RelativityCore
import SwiftUI

struct GlobalApprovalBanner: View {
    let manager: MultiHostManager
    let approval: ScopedApproval
    let onInspect: () -> Void

    @State private var isSubmitting = false

    private var hostProfile: HostProfile? {
        manager.host(for: approval.hostId)
    }

    private var allowOption: PermissionOption? {
        approval.options.first(where: { ($0.kind ?? "").contains("allow") || $0.optionId == "allow" })
            ?? approval.options.first
    }

    private var denyOption: PermissionOption? {
        approval.options.first(where: { ($0.kind ?? "").contains("reject") || $0.optionId == "deny" })
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let hostProfile {
                        HostBadge(
                            name: hostProfile.displayName,
                            color: hostProfile.accentColor,
                            isOnline: manager.hostStates[hostProfile.id]?.isConnected == true
                        )
                    }
                    Text(approval.toolName)
                        .font(.caption.weight(.semibold))
                }
                Text(approval.toolCall["title"]?.stringValue ?? approval.toolCall.singleLineSummary)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onInspect)

            Spacer(minLength: 4)

            if let denyOption {
                Button("Deny") {
                    submit(optionId: denyOption.optionId)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .disabled(isSubmitting)
            }

            if let allowOption {
                Button("Allow") {
                    submit(optionId: allowOption.optionId)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isSubmitting)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.orange.opacity(0.5), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
    }

    private func submit(optionId: String) {
        isSubmitting = true
        Task {
            _ = try? await manager.respondToApproval(approval, optionId: optionId)
            isSubmitting = false
        }
    }
}

struct ApprovalDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: MultiHostManager
    let approval: ScopedApproval

    @State private var isSubmitting = false
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let host = manager.host(for: approval.hostId) {
                        HStack {
                            HostBadge(name: host.displayName, color: host.accentColor)
                            Spacer()
                            Text(approval.createdAt)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(approval.toolName)
                            .font(.headline)
                        if let title = approval.toolCall["title"]?.stringValue {
                            Text(title)
                                .font(.subheadline.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Tool Payload")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(approval.toolCall.prettyPrinted)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }

                    if let statusMessage {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding()
            }
            .navigationTitle("Permission Request")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 10) {
                    ForEach(approval.options) { option in
                        let isReject = (option.kind ?? "").contains("reject") || option.optionId == "deny"
                        Button(option.name) {
                            submit(optionId: option.optionId)
                        }
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.borderedProminent)
                        .tint(isReject ? .red : .accentColor)
                        .disabled(isSubmitting)
                    }
                }
                .padding()
                .background(.bar)
            }
        }
    }

    private func submit(optionId: String) {
        isSubmitting = true
        Task {
            do {
                let res = try await manager.respondToApproval(approval, optionId: optionId)
                if !res.applied {
                    statusMessage = "Already resolved (\(res.reason ?? "done"))."
                }
                dismiss()
            } catch {
                statusMessage = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}
