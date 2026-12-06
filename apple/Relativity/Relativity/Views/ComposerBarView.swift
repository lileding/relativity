import AVFoundation
import Observation
import PhotosUI
import RelativityCore
import Speech
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ComposerBarView: View {
    let manager: MultiHostManager
    let scopedId: ScopedSessionID
    let summary: SessionSummary?

    @State private var draftText: String = ""
    @State private var macEditorHeight: CGFloat = 24
    @State private var attachments: [PromptAttachment] = []
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var showCamera = false
    @State private var isSending = false
    @State private var errorText: String?
    @State private var dictation = SpeechDictationController()
    @State private var dictationPrefix: String = ""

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

    private var modelOption: ConfigOption? {
        summary?.configOptions?.first {
            ($0.category ?? "").lowercased() == "model"
                || $0.id.lowercased() == "model"
                || $0.name.lowercased().contains("model")
        }
    }

    private var thoughtOption: ConfigOption? {
        summary?.configOptions?.first {
            ($0.category ?? "").lowercased().contains("thought")
                || $0.id.lowercased().contains("thought")
                || $0.name.lowercased().contains("think")
        }
    }

    private var modeOption: ConfigOption? {
        summary?.configOptions?.first {
            ($0.category ?? "").lowercased() == "mode"
                || $0.id.lowercased() == "mode"
                || $0.name.lowercased().contains("mode")
                || $0.name.lowercased().contains("permission")
        }
    }

    private var activeModelLabel: String? {
        guard let opt = modelOption else { return nil }
        return opt.options.first(where: { $0.value == opt.currentValue })?.name ?? opt.currentValue
    }

    private var activeThoughtLabel: String? {
        guard let opt = thoughtOption else { return nil }
        return opt.options.first(where: { $0.value == opt.currentValue })?.name ?? opt.currentValue
    }

    private var activeModeLabel: String? {
        if let opt = modeOption {
            return opt.options.first(where: { $0.value == opt.currentValue })?.name ?? opt.currentValue
        }
        if let modes = summary?.modes {
            return modes.availableModes.first(where: { $0.id == modes.currentModeId })?.name ?? modes.currentModeId
        }
        return nil
    }

    private var trimmedDraft: String {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        isHostOnline && (!trimmedDraft.isEmpty || !attachments.isEmpty) && !isSending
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
                                .relativityGlassCard(cornerRadius: 10, interactive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let displayedError = errorText ?? dictation.errorMessage {
                Text(displayedError)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
            }

            VStack(alignment: .leading, spacing: 8) {
                if !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachments) { att in
                                AttachmentChipView(attachment: att) {
                                    attachments.removeAll(where: { $0.id == att.id })
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                borderlessEditor

                HStack(alignment: .center, spacing: 8) {
                    addAttachmentMenu
                    modelThinkingMenu

                    Spacer(minLength: 6)

                    contextUsageBadge
                    permissionModeMenu
                    voiceInputButton

                    if isRunning {
                        Button {
                            cancelTurn()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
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
                    .help(isRunning ? "Steer current turn" : "Send message")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .relativityGlassCard(cornerRadius: 22)
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 5,
            matching: .images
        )
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
        #if os(iOS)
        .sheet(isPresented: $showCamera) {
            CameraCaptureSheet { imageData in
                if let imageData {
                    attachments.append(
                        PromptAttachment(
                            filename: "photo-\(Int(Date().timeIntervalSince1970)).jpg",
                            mimeType: "image/jpeg",
                            data: imageData,
                            isImage: true
                        )
                    )
                }
                showCamera = false
            }
        }
        #endif
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            Task { await loadPickedPhotos(newItems) }
        }
    }

    @ViewBuilder
    private var borderlessEditor: some View {
        ZStack(alignment: .topLeading) {
            if draftText.isEmpty {
                Text(isRunning ? "Steer current turn..." : "Message \(summary?.harnessId ?? "agent") (type / for commands)...")
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
                    .allowsHitTesting(false)
            }

            #if os(macOS)
            AutoGrowingMacTextView(
                text: $draftText,
                measuredHeight: $macEditorHeight,
                isEditable: isHostOnline,
                onSubmit: sendPrompt
            )
            .frame(height: macEditorHeight)
            #else
            TextField("", text: $draftText, axis: .vertical)
                .font(.body)
                .lineLimit(1...7)
                .textFieldStyle(.plain)
                .scrollIndicators(.visible)
                .disabled(!isHostOnline)
            #endif
        }
    }

    @ViewBuilder
    private var addAttachmentMenu: some View {
        Menu {
            #if os(iOS)
            Button {
                showCamera = true
            } label: {
                Label("Take Photo", systemImage: "camera")
            }
            #elseif os(macOS)
            Button {
                captureScreenshotMac()
            } label: {
                Label("Take Screenshot", systemImage: "camera.viewfinder")
            }
            #endif

            Button {
                showPhotoPicker = true
            } label: {
                Label("Photo Library", systemImage: "photo.on.rectangle")
            }

            Button {
                showFileImporter = true
            } label: {
                Label("Choose File", systemImage: "doc")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.07), in: Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!isHostOnline)
        .help("Add photos, camera capture, or files")
    }

    @ViewBuilder
    private var modelThinkingMenu: some View {
        if let modelOpt = modelOption {
            Menu {
                if let thoughtOpt = thoughtOption {
                    ForEach(modelOpt.options) { modelChoice in
                        Menu {
                            Section("Thinking Level") {
                                ForEach(thoughtOpt.options) { level in
                                    Button {
                                        selectModelAndThinking(
                                            modelOpt: modelOpt,
                                            modelValue: modelChoice.value,
                                            thoughtOpt: thoughtOpt,
                                            thoughtValue: level.value
                                        )
                                    } label: {
                                        HStack {
                                            Text(level.name)
                                            if modelChoice.value == modelOpt.currentValue
                                                && level.value == thoughtOpt.currentValue {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Text(modelChoice.name)
                                if modelChoice.value == modelOpt.currentValue {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } else {
                    ForEach(modelOpt.options) { modelChoice in
                        Button {
                            selectOption(configId: modelOpt.id, value: modelChoice.value)
                        } label: {
                            HStack {
                                Text(modelChoice.name)
                                if modelChoice.value == modelOpt.currentValue {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(activeModelLabel ?? "Model")
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                    if let thoughtLabel = activeThoughtLabel {
                        Text(thoughtLabel)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .tint(.primary)
            .disabled(!isHostOnline)
            .help("Select model and thinking level")
        } else if let thoughtOpt = thoughtOption {
            Menu {
                ForEach(thoughtOpt.options) { level in
                    Button {
                        selectOption(configId: thoughtOpt.id, value: level.value)
                    } label: {
                        HStack {
                            Text(level.name)
                            if level.value == thoughtOpt.currentValue {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(activeThoughtLabel ?? "Thinking")
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .tint(.primary)
            .disabled(!isHostOnline)
        }
    }

    @ViewBuilder
    private var contextUsageBadge: some View {
        if let usage = manager.contextUsage[scopedId], usage.size > 0 {
            let ratio = min(max(Double(usage.used) / Double(usage.size), 0), 1)
            let pct = Int(ratio * 100)
            HStack(spacing: 4) {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.15), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: ratio)
                        .stroke(ratio > 0.8 ? Color.orange : Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 12, height: 12)

                Text("\(pct)%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .help("Context window: \(usage.used) / \(usage.size) tokens")
        }
    }

    @ViewBuilder
    private var permissionModeMenu: some View {
        if let modeOpt = modeOption {
            Menu {
                ForEach(modeOpt.options) { choice in
                    Button {
                        selectOption(configId: modeOpt.id, value: choice.value)
                    } label: {
                        HStack {
                            Text(choice.name)
                            if choice.value == modeOpt.currentValue {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "shield")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(activeModeLabel ?? "Mode")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .tint(.primary)
            .disabled(!isHostOnline)
            .help("Execution permission mode")
        } else if let modes = summary?.modes, !modes.availableModes.isEmpty {
            Menu {
                ForEach(modes.availableModes) { mode in
                    Button {
                        selectSessionMode(mode.id)
                    } label: {
                        HStack {
                            Text(mode.name)
                            if mode.id == modes.currentModeId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "shield")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(activeModeLabel ?? "Mode")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .tint(.primary)
            .disabled(!isHostOnline)
            .help("Execution permission mode")
        }
    }

    private var voiceInputButton: some View {
        Button {
            if !dictation.isRecording {
                let existing = draftText.trimmingCharacters(in: .newlines)
                dictationPrefix = existing.isEmpty ? "" : existing + " "
            }
            dictation.toggle { spoken in
                draftText = dictationPrefix + spoken
            }
        } label: {
            Image(systemName: dictation.isRecording ? "mic.fill" : "mic")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(dictation.isRecording ? Color.white : Color.secondary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(dictation.isRecording ? Color.red : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(!isHostOnline)
        .help(dictation.isRecording ? "Stop voice input" : "Voice dictation")
    }

    private func sendPrompt() {
        if dictation.isRecording {
            dictation.stop()
        }
        let prompt = trimmedDraft
        let outgoingAttachments = attachments
        guard !prompt.isEmpty || !outgoingAttachments.isEmpty else { return }

        draftText = ""
        attachments = []
        errorText = nil
        isSending = true
        Task {
            do {
                try await manager.sendPrompt(
                    to: scopedId,
                    text: prompt,
                    attachments: outgoingAttachments
                )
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

    private func selectModelAndThinking(
        modelOpt: ConfigOption,
        modelValue: String,
        thoughtOpt: ConfigOption,
        thoughtValue: String
    ) {
        Task {
            do {
                var latestOptions = summary?.configOptions ?? []
                if modelValue != modelOpt.currentValue {
                    latestOptions = try await manager.setConfigOption(
                        on: scopedId,
                        configId: modelOpt.id,
                        value: modelValue
                    )
                }
                let updatedThought = latestOptions.first(where: { $0.id == thoughtOpt.id }) ?? thoughtOpt
                if updatedThought.options.contains(where: { $0.value == thoughtValue }),
                   updatedThought.currentValue != thoughtValue {
                    try await manager.setConfigOption(
                        on: scopedId,
                        configId: thoughtOpt.id,
                        value: thoughtValue
                    )
                }
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func selectSessionMode(_ modeId: String) {
        Task {
            do {
                try await manager.setMode(on: scopedId, modeId: modeId)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        var added: [PromptAttachment] = []
        for (idx, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            let mime = type?.preferredMIMEType ?? "image/jpeg"
            added.append(
                PromptAttachment(
                    filename: "photo-\(Int(Date().timeIntervalSince1970))-\(idx + 1).\(ext)",
                    mimeType: mime,
                    data: data,
                    isImage: true
                )
            )
        }
        attachments.append(contentsOf: added)
        selectedPhotoItems = []
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                guard let data = try? Data(contentsOf: url) else { continue }
                let utType = UTType(filenameExtension: url.pathExtension)
                let isImage = utType?.conforms(to: .image) ?? false
                let mime = utType?.preferredMIMEType ?? (isImage ? "image/png" : "application/octet-stream")
                attachments.append(
                    PromptAttachment(
                        filename: url.lastPathComponent,
                        mimeType: mime,
                        data: data,
                        isImage: isImage
                    )
                )
            }
        case .failure(let err):
            errorText = err.localizedDescription
        }
    }

    #if os(macOS)
    private func captureScreenshotMac() {
        Task.detached(priority: .userInitiated) {
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("relativity_shot_\(UUID().uuidString).png")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-i", "-x", tmpURL.path]
            try? process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  FileManager.default.fileExists(atPath: tmpURL.path),
                  let data = try? Data(contentsOf: tmpURL) else {
                return
            }
            try? FileManager.default.removeItem(at: tmpURL)
            let att = PromptAttachment(
                filename: "screenshot-\(Int(Date().timeIntervalSince1970)).png",
                mimeType: "image/png",
                data: data,
                isImage: true
            )
            await MainActor.run {
                attachments.append(att)
            }
        }
    }
    #endif
}

private struct AttachmentChipView: View {
    let attachment: PromptAttachment
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if attachment.isImage, let imgView = thumbnailImage {
                imgView
                    .resizable()
                    .scaledToFill()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(systemName: "doc.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(attachment.filename)
                .font(.caption)
                .lineLimit(1)
                .frame(maxWidth: 140, alignment: .leading)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var thumbnailImage: Image? {
        #if os(macOS)
        guard let nsImage = NSImage(data: attachment.data) else { return nil }
        return Image(nsImage: nsImage)
        #elseif os(iOS)
        guard let uiImage = UIImage(data: attachment.data) else { return nil }
        return Image(uiImage: uiImage)
        #else
        return nil
        #endif
    }
}

#if os(macOS)
private struct AutoGrowingMacTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let isEditable: Bool
    let onSubmit: () -> Void

    private static let minHeight: CGFloat = 24
    private static let maxHeight: CGFloat = 150

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.scrollerStyle = .overlay

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        scrollView.documentView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
            textView.isSelectable = true
        }
        if textView.string != text && !textView.hasMarkedText() {
            textView.string = text
        }

        let coordinator = context.coordinator
        DispatchQueue.main.async {
            coordinator.recalculateHeight()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AutoGrowingMacTextView
        weak var scrollView: NSScrollView?
        weak var textView: NSTextView?

        init(_ parent: AutoGrowingMacTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let nextText = textView.string
            if parent.text != nextText {
                parent.text = nextText
            }
            recalculateHeight()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if textView.hasMarkedText() {
                    return false
                }
                if NSEvent.modifierFlags.contains(.shift) {
                    return false
                }
                parent.onSubmit()
                return true
            }
            return false
        }

        func recalculateHeight() {
            guard let textView,
                  let scrollView,
                  let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else { return }

            let targetWidth = max(scrollView.contentSize.width, 120)
            if textContainer.containerSize.width != targetWidth {
                textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
            }
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let rawHeight = ceil(usedRect.height + textView.textContainerInset.height * 2)
            let clamped = min(max(rawHeight, AutoGrowingMacTextView.minHeight), AutoGrowingMacTextView.maxHeight)

            let needsScroll = rawHeight > AutoGrowingMacTextView.maxHeight
            if scrollView.hasVerticalScroller != needsScroll {
                scrollView.hasVerticalScroller = needsScroll
            }
            if abs(parent.measuredHeight - clamped) > 0.5 {
                parent.measuredHeight = clamped
            }
        }
    }
}
#endif

@MainActor
@Observable
private final class SpeechDictationController {
    var isRecording = false
    var errorMessage: String?

    private let recognizer = SFSpeechRecognizer()
    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    func toggle(onTranscript: @escaping @MainActor (String) -> Void) {
        if isRecording {
            stop()
        } else {
            Task { await start(onTranscript: onTranscript) }
        }
    }

    func stop() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        audioEngine = nil
        request = nil
        task = nil
        isRecording = false
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func start(onTranscript: @escaping @MainActor (String) -> Void) async {
        errorMessage = nil

        let speechAuth = await requestSpeechAuthorization()
        guard speechAuth == .authorized else {
            errorMessage = "Speech recognition permission denied."
            return
        }

        let micAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        guard micAllowed else {
            errorMessage = "Microphone permission denied."
            return
        }

        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognizer unavailable."
            return
        }

        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            #endif

            let engine = AVAudioEngine()
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true

            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            Self.installAudioTap(on: inputNode, bufferSize: 1024, format: format, request: req)

            engine.prepare()
            try engine.start()

            self.audioEngine = engine
            self.request = req
            self.isRecording = true

            self.task = recognizer.recognitionTask(with: req) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                let errMsg = error?.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let text {
                        onTranscript(text)
                    }
                    if isFinal || errMsg != nil {
                        self.stop()
                    }
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            stop()
        }
    }

    private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private nonisolated static func installAudioTap(
        on node: AVAudioInputNode,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest
    ) {
        node.installTap(onBus: 0, bufferSize: bufferSize, format: format) { buffer, _ in
            request.append(buffer)
        }
    }
}

#if os(iOS)
private struct CameraCaptureSheet: UIViewControllerRepresentable {
    let onCapture: (Data?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onCapture: (Data?) -> Void

        init(onCapture: @escaping (Data?) -> Void) {
            self.onCapture = onCapture
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let image = info[.originalImage] as? UIImage
            let data = image?.jpegData(compressionQuality: 0.85)
            onCapture(data)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCapture(nil)
        }
    }
}
#endif
