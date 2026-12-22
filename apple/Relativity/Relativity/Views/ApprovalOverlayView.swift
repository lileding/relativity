import RelativityCore
import SwiftUI

extension ScopedApproval {
    fileprivate var needsForm: Bool {
        toolName == "item/tool/requestUserInput" || toolName == "mcpServer/elicitation/request" || toolName == "elicitation/create"
    }
}

struct GlobalApprovalBanner: View {
    let manager: MultiHostManager
    let approval: ScopedApproval
    let onInspect: () -> Void

    @State private var isSubmitting = false
    #if os(macOS)
    @State private var isPreviewExpanded = true
    #endif
    @State private var submissionError: String?

    private var bannerCornerRadius: CGFloat {
        #if os(macOS)
        return 16
        #else
        return 20
        #endif
    }

    private var hostProfile: HostProfile? {
        manager.host(for: approval.hostId)
    }

    private var allowOnceOption: PermissionOption? {
        approval.options.first(where: { ($0.kind ?? "") == "allow_once" || $0.optionId == "allow" })
            ?? approval.options.first(where: {
                let kind = $0.kind ?? ""
                return kind.contains("allow") && !kind.contains("always")
            })
    }

    private var allowAlwaysOption: PermissionOption? {
        approval.options.first(where: {
            let k = $0.kind ?? ""
            return k.contains("always") && k.contains("allow") && $0.optionId != allowOnceOption?.optionId
        })
    }

    private var denyOption: PermissionOption? {
        approval.options.first(where: { ($0.kind ?? "").contains("reject") || $0.optionId == "deny" })
    }

    private var commandSummary: String {
        approval.toolCall["title"]?.stringValue ?? approval.toolCall.singleLineSummary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            #if os(iOS)
            Button(action: onInspect) {
                HStack {
                    Label("Approval needed", systemImage: "hand.raised.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.orange)
                    Spacer()
                    Image(systemName: "info.circle").accessibilityLabel("Details")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text([hostProfile?.displayName ?? approval.hostId, approval.toolName].joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(commandSummary)
                .font(.footnote.monospaced())
                .lineLimit(3)
                .textSelection(.enabled)
            #else
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.16))
                        .frame(width: 32, height: 32)
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.orange)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Approval Needed")
                            .font(.system(size: 13, weight: .semibold))
                        Text(approval.toolName)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.14), in: Capsule())

                        if let hostProfile {
                            HostBadge(
                                name: hostProfile.displayName,
                                color: hostProfile.accentColor,
                                isOnline: manager.hostStates[hostProfile.id]?.isConnected == true
                            )
                        }
                    }

                    Text(commandSummary)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Button(isPreviewExpanded ? "Collapse" : "Inspect") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isPreviewExpanded.toggle()
                    }
                }
                .relativityGlassButton(prominent: false)
                .controlSize(.small)

                Button("Details...") {
                    onInspect()
                }
                .relativityGlassButton(prominent: false)
                .controlSize(.small)
            }

            if isPreviewExpanded {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(approval.toolCall.prettyPrinted)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 96)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
            }

            #endif
            if let submissionError {
                Text(submissionError).font(.caption).foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                #if os(macOS)
                Spacer()
                #endif

                if let denyOption {
                    Button(denyOption.name) {
                        submit(optionId: denyOption.optionId)
                    }
                    .relativityGlassButton(prominent: false)
                    .tint(.red)
                    .disabled(isSubmitting)
                    #if os(macOS)
                    .keyboardShortcut(.escape, modifiers: [])
                    #endif
                }

                if let allowAlwaysOption {
                    Button(allowAlwaysOption.name) {
                        submit(optionId: allowAlwaysOption.optionId)
                    }
                    .relativityGlassButton(prominent: false)
                    .disabled(isSubmitting)
                }

                if let allowOnceOption {
                    Button(approval.needsForm ? "Answer…" : allowOnceOption.name) {
                        if approval.needsForm || approval.toolName == "item/permissions/requestApproval" {
                            onInspect()
                        } else {
                            submit(optionId: allowOnceOption.optionId)
                        }
                    }
                    .relativityGlassButton(prominent: true)
                    .disabled(isSubmitting)
                    #if os(macOS)
                    .keyboardShortcut(.return, modifiers: .command)
                    #endif
                }
            }
            #if os(iOS)
            .controlSize(.regular)
            .frame(maxWidth: .infinity)
            .tint(.blue)
            #else
            .controlSize(.small)
            #endif
        }
        .padding(14)
        .relativityGlassCard(cornerRadius: bannerCornerRadius, tint: Color.orange.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: bannerCornerRadius, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.40), lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
    }

    private func submit(optionId: String) {
        isSubmitting = true
        Task {
            do {
                let result = try await manager.respondToApproval(approval, optionId: optionId)
                if !result.applied { submissionError = "Already resolved." }
            } catch {
                submissionError = error.localizedDescription
            }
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
    @State private var didCopyPayload = false
    @State private var selections: [String: [String]] = [:]
    @State private var responses: [String: String] = [:]

    private func response(_ key: String) -> Binding<String> {
        Binding(get: { responses[key] ?? "" }, set: { responses[key] = $0 })
    }

    private var raw: JSONValue { approval.toolCall["rawInput"] ?? .null }

    @ViewBuilder
    private var form: some View {
        if approval.toolName == "item/tool/requestUserInput" {
            ForEach(raw["questions"]?.arrayValue ?? [], id: \.self) { question in
                if let key = question["id"]?.stringValue {
                    Text(question["question"]?.stringValue ?? key).font(.headline)
                    ForEach(question["options"]?.arrayValue ?? [], id: \.self) { option in
                        if let label = option["label"]?.stringValue {
                            Button {
                                responses[key] = label
                            } label: {
                                HStack(alignment: .top) {
                                    Image(systemName: responses[key] == label ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading) {
                                        Text(label)
                                        if let detail = option["description"]?.stringValue {
                                            Text(detail).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if question["isSecret"]?.boolValue == true {
                        SecureField("Answer", text: response(key))
                    } else if question["isOther"]?.boolValue == true
                        || question["options"]?.arrayValue?.isEmpty != false
                    {
                        TextField("Answer", text: response(key), axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
        } else if let schema = raw["requestedSchema"] {
            if let server = raw["serverName"]?.stringValue { Text(server).font(.headline) }
            ForEach(ElicitationField.fields(schema)) { field in
                Text(field.title).font(.headline)
                if let detail = field.detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
                if field.choices.isEmpty {
                    TextField(field.title, text: response(field.id), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                } else {
                    ForEach(field.choices) { choice in
                        choiceButton(field, choice)
                    }
                }
            }
        }
    }

    private func choiceButton(_ field: ElicitationField, _ choice: ElicitationField.Choice) -> some View {
        let key = field.id
        let selected = field.multiple
            ? selections[key, default: []].contains(choice.value) : responses[key] == choice.value
        return Button {
            if field.multiple {
                if selected { selections[key]?.removeAll { $0 == choice.value } }
                else { selections[key, default: []].append(choice.value) }
            } else {
                responses[key] = selected ? nil : choice.value
            }
        } label: {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: field.multiple
                    ? (selected ? "checkmark.square.fill" : "square")
                    : (selected ? "checkmark.circle.fill" : "circle"))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(choice.title)
                    if let detail = choice.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
            }
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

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

                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.orange.opacity(0.15))
                                .frame(width: 34, height: 34)
                            Image(systemName: "exclamationmark.shield.fill")
                                .foregroundStyle(.orange)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(approval.toolName)
                                .font(.headline)
                            if let title = approval.toolCall["title"]?.stringValue {
                                Text(title)
                                    .font(.subheadline.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if approval.needsForm {
                        form
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Tool Payload")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    PlatformClipboard.copy(approval.toolCall.prettyPrinted)
                                    didCopyPayload = true
                                    Task {
                                        try? await Task.sleep(for: .seconds(1.5))
                                        didCopyPayload = false
                                    }
                                } label: {
                                    Label(
                                        didCopyPayload ? "Copied" : "Copy",
                                        systemImage: didCopyPayload ? "checkmark" : "doc.on.doc"
                                    )
                                    .font(.caption2)
                                }
                                .relativityGlassButton(prominent: false)
                                .controlSize(.mini)
                            }
                            Text(approval.toolCall.prettyPrinted)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                                )
                        }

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
                        .relativityGlassButton(prominent: !isReject)
                        .tint(isReject ? .red : .accentColor)
                        .disabled(isSubmitting)
                    }
                }
                .padding()
                .background(.bar)
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 380)
        .relativitySheetSurface(focused: true)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func submit(optionId: String) {
        isSubmitting = true
        Task {
            do {
                var answers = responses.mapValues { text -> JSONValue in
                    approval.toolName == "item/tool/requestUserInput" ? .array([.string(text)]) : .string(text)
                }
                for (id, choices) in selections where !choices.isEmpty {
                    answers[id] = .array(choices.map(JSONValue.string))
                }
                let res = try await manager.respondToApproval(
                    approval, optionId: optionId, answers: optionId == "accept" ? answers : [:]
                )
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
