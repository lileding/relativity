import RemoteAgyCore
import SwiftUI

struct ApprovalSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteAgyStore
    let approval: ApprovalRequest

    @State private var denyReason = ""
    @State private var isSubmitting = false

    var body: some View {
        NavigationStack {
            Form {
                Section("请求工具") {
                    LabeledContent("工具名", value: approval.toolName)
                    if let stepIdx = approval.stepIdx {
                        LabeledContent("Step", value: "#\(stepIdx)")
                    }
                    if let cwd = approval.cwd, !cwd.isEmpty {
                        LabeledContent("工作目录", value: cwd)
                    }
                    LabeledContent("状态", value: statusLabel(approval.status))
                }

                Section("调用参数") {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(approval.toolArgs.prettyPrinted)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.vertical, 4)
                    }
                }

                if approval.status == .pending {
                    Section("拒绝原因（可选）") {
                        TextField("例如：暂不执行破坏性命令", text: $denyReason)
                    }

                    Section {
                        Button {
                            submit(.allow)
                        } label: {
                            Label("允许执行 (Allow)", systemImage: "checkmark.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSubmitting)

                        Button(role: .destructive) {
                            submit(.deny)
                        } label: {
                            Label("拒绝执行 (Deny)", systemImage: "xmark.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isSubmitting)

                        Button {
                            submit(.ask)
                        } label: {
                            Label("交回 Mac 桌面弹窗审批", systemImage: "desktopcomputer")
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(isSubmitting)
                    }
                }
            }
            .navigationTitle("远程权限审批")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func submit(_ decision: ApprovalDecisionKind) {
        isSubmitting = true
        Task {
            let trimmed = denyReason.trimmingCharacters(in: .whitespacesAndNewlines)
            await store.decideApproval(
                id: approval.id,
                decision: decision,
                reason: trimmed.isEmpty ? nil : trimmed
            )
            isSubmitting = false
            dismiss()
        }
    }

    private func statusLabel(_ status: ApprovalStatus) -> String {
        switch status {
        case .pending: return "等待决策"
        case .allowed: return "已允许"
        case .denied: return "已拒绝"
        case .fallbackDesktop: return "已交回桌面"
        }
    }
}
