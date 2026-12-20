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

@Observable
final class ComposerDraft {
    var text = ""
    var attachments: [PromptAttachment] = []
    var isSending = false
    var errorText: String?
}

#if os(iOS)
@Observable
final class MobileDrafts {
    @ObservationIgnored private var sessions: [ScopedSessionID: ComposerDraft] = [:]

    subscript(id: ScopedSessionID) -> ComposerDraft {
        if let draft = sessions[id] { return draft }
        let draft = ComposerDraft()
        sessions[id] = draft
        return draft
    }

    func retain(_ ids: Set<ScopedSessionID>) {
        sessions = sessions.filter { ids.contains($0.key) }
    }
}
#endif

struct ComposerBarView: View {
    @Bindable var draft: ComposerDraft
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .body) private var editorSize: CGFloat = 18
    @State private var showModels = false
    @FocusState private var editorFocused: Bool
    #endif
    let manager: MultiHostManager
    let scopedId: ScopedSessionID
    let summary: SessionSummary?

    @Environment(\.relativityFontScale) private var fontScale
    @Environment(\.colorScheme) private var scheme
    @State private var applyingModel = false
    @State private var macEditorHeight: CGFloat = 24
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var showCamera = false
    @State private var dictation = SpeechDictationController()
    @State private var dictationPrefix: String = ""

    private var isRunning: Bool {
        summary?.runState == .running || summary?.runState == .waitingApproval
    }

    private var isHostOnline: Bool {
        manager.hostStates[scopedId.hostId]?.isConnected == true
    }

    private var placeholderText: String {
        if isRunning { return "Steer current turn..." }
        let prompt = "Message \(summary?.harnessId ?? "agent")"
        #if os(iOS)
        if sizeClass == .compact { return "\(prompt) · / commands" }
        #endif
        return "\(prompt) (type / for commands)..."
    }

    private var commands: [AvailableCommand] {
        manager.availableCommands[scopedId] ?? []
    }

    private var matchingCommands: [AvailableCommand] {
        guard draft.text.hasPrefix("/") && !draft.text.contains(" ") && !draft.text.contains("\n") else {
            return []
        }
        let prefix = String(draft.text.dropFirst()).lowercased()
        if prefix.isEmpty {
            return Array(commands.prefix(6))
        }
        return Array(commands.filter { $0.name.lowercased().contains(prefix) }.prefix(6))
    }

    private let classifiedConfig: ComposerConfigClassification

    init(draft: ComposerDraft, manager: MultiHostManager, scopedId: ScopedSessionID, summary: SessionSummary?) {
        self.draft = draft
        self.manager = manager
        self.scopedId = scopedId
        self.summary = summary
        classifiedConfig = .classify(summary?.configOptions)
    }

    private var activeModelLabel: String? {
        guard let opt = classifiedConfig.model else { return nil }
        return opt.options.first(where: { $0.value == opt.currentValue })?.name ?? opt.currentValue
    }

    private var activeThoughtLabel: String? {
        guard let opt = classifiedConfig.thought else { return nil }
        return opt.options.first(where: { $0.value == opt.currentValue })?.name ?? opt.currentValue
    }

    private var activeModeLabel: String? {
        if let opt = classifiedConfig.mode {
            return opt.options.first(where: { $0.value == opt.currentValue })?.name ?? opt.currentValue
        }
        if let modes = summary?.modes {
            return modes.availableModes.first(where: { $0.id == modes.currentModeId })?.name ?? modes.currentModeId
        }
        return nil
    }

    private var trimmedDraft: String {
        draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        isHostOnline && !applyingModel && !draft.isSending && (!trimmedDraft.isEmpty || !draft.attachments.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !matchingCommands.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(matchingCommands) { cmd in
                            Button {
                                draft.text = "/\(cmd.name) "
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

            if let displayedError = draft.errorText ?? dictation.errorMessage {
                Text(displayedError)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
            }

            VStack(alignment: .leading, spacing: 8) {
                if !draft.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(draft.attachments) { att in
                                AttachmentChipView(attachment: att) {
                                    draft.attachments.removeAll(where: { $0.id == att.id })
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                borderlessEditor

                HStack(alignment: .center, spacing: 8) {
                    HStack(alignment: .center, spacing: 6) {
                        addAttachmentMenu
                        modelThinkingMenu
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(alignment: .center, spacing: 6) {
                        #if os(iOS)
                        if sizeClass == .regular { contextUsageBadge }
                        #else
                        contextUsageBadge
                        #endif
                        permissionModeMenu
                        voiceInputButton

                        if isRunning {
                            Button {
                                cancelTurn()
                            } label: {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.red))
                                    #if os(iOS)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                                    #endif
                            }
                            .buttonStyle(.plain)
                            .keyboardShortcut(".", modifiers: .command)
                            .accessibilityLabel("Cancel current turn")
                            .help("Cancel current turn (Cmd+.)")
                        }

                        if !isRunning || canSend {
                            sendButton
                        }
                    }
                    .layoutPriority(1)
                }
                .frame(minHeight: 32)
            }
            #if os(iOS)
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 5)
            .relativityGlassCard(cornerRadius: 26)
            #else
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .modifier(ComposerGlass())
            #endif
            .shadow(color: .black.opacity(0.08), radius: 9, x: 0, y: 4)
        }
        #if os(macOS)
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            handleFileImport(.success(urls))
            return true
        }
        #endif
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
                    draft.attachments.append(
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
        #if os(macOS)
        AutoGrowingMacTextView(
            text: $draft.text,
            measuredHeight: $macEditorHeight,
            placeholder: placeholderText,
            fontSize: 14 * fontScale,
            isEditable: isHostOnline,
            onPaste: { board in
                if let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
                    handleFileImport(.success(files))
                    return true
                }
                do {
                    guard let item = board.pasteboardItems?.first,
                          let image = try PromptAttachment.pastedImage(from: item) else { return false }
                    draft.attachments.append(image)
                } catch {
                    draft.errorText = error.localizedDescription
                }
                return true
            },
            onSubmit: sendPrompt
        )
        .frame(height: max(38, macEditorHeight), alignment: .top)
        #else
        TextField(
            "",
            text: $draft.text,
            prompt: Text(placeholderText),
            axis: .vertical
        )
        .font(Font(ConversationFont.composer(size: editorSize)))
        .textFieldStyle(.plain)
        .focused($editorFocused)
        .padding(.horizontal, 6)
        .lineLimit(1...7)
        .scrollIndicators(.automatic)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture { editorFocused = true }
        }
        .disabled(!isHostOnline)
        #endif
    }

    private var plusTriggerLabel: some View {
        Image(systemName: "plus")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.secondary)
            #if os(iOS)
            .frame(width: 36, height: 36)
            #else
            .frame(width: 28, height: 28)
            #endif
            .background(Color.primary.opacity(0.08), in: Circle())
            #if os(iOS)
            .frame(width: 44, height: 44)
            .accessibilityLabel("Add attachment")
            #endif
            .contentShape(Circle())
    }

    @ViewBuilder
    private var addAttachmentMenu: some View {
        #if os(macOS)
        MacAnchoredMenuButton(placement: .aboveLeading, items: {
            [
                .action(title: "Take Screenshot", symbol: "camera.viewfinder") {
                    captureScreenshotMac()
                },
                .action(title: "Photo Library", symbol: "photo.on.rectangle") {
                    showPhotoPicker = true
                },
                .action(title: "Choose File...", symbol: "doc") {
                    showFileImporter = true
                }
            ]
        }) {
            plusTriggerLabel
        }
        .disabled(!isHostOnline)
        .help("Add screenshot, photo, or file")
        #else
        Menu {
            if sizeClass == .compact, let usage = manager.contextUsage[scopedId], usage.size > 0 {
                Text("Context: \(usage.used) / \(usage.size) tokens")
            }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { showCamera = true } label: {
                    Label("Take Photo", systemImage: "camera")
                }
            }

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
            plusTriggerLabel
        }
        .buttonStyle(.plain)
        .disabled(!isHostOnline)
        #endif
    }

    @ViewBuilder
    private var modelThinkingMenu: some View {
        let modelOpt = classifiedConfig.model
        let thoughtOpt = classifiedConfig.thought

        if modelOpt != nil || thoughtOpt != nil {
            #if os(macOS)
            MacAnchoredMenuButton(placement: .aboveLeading, items: {
                macModelMenuSpecs(modelOpt: modelOpt, thoughtOpt: thoughtOpt)
            }) {
                modelTriggerLabel(hasModel: modelOpt != nil)
            }
            .disabled(!isHostOnline)
            .help("Select model and thinking level")
            #else
            Button {
                showModels = true
            } label: {
                modelTriggerLabel(hasModel: modelOpt != nil)
            }
            .buttonStyle(.plain)
            .disabled(!isHostOnline || applyingModel)
            .sheet(isPresented: $showModels) {
                ModelPickerSheet(model: modelOpt, thought: thoughtOpt, online: isHostOnline) { model, thought in
                    selectModelAndThinking(
                        modelOpt: modelOpt, modelValue: model, thoughtOpt: thoughtOpt, thoughtValue: thought
                    )
                }
            }
            #endif
        }
    }

    private func modelTriggerLabel(hasModel: Bool) -> some View {
        HStack(spacing: 5) {
            if hasModel {
                Text(activeModelLabel ?? "Model")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let thoughtLabel = activeThoughtLabel {
                    Text(thoughtLabel)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if let thoughtLabel = activeThoughtLabel {
                Text(thoughtLabel)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            if applyingModel {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        #if os(iOS)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityLabel("Model and reasoning")
        .accessibilityValue([activeModelLabel, activeThoughtLabel].compactMap { $0 }.joined(separator: ", "))
        #else
        .frame(minHeight: 28)
        .contentShape(Capsule())
        #endif
    }

    #if os(macOS)
    private func macModelMenuSpecs(modelOpt: ConfigOption?, thoughtOpt: ConfigOption?) -> [MacMenuItemSpec] {
        if let modelOpt, let thoughtOpt {
            return modelOpt.options.map { modelChoice in
                let isCurrentModel = (modelChoice.value == modelOpt.currentValue)
                let children: [MacMenuItemSpec] = thoughtOpt.options.map { level in
                    .action(
                        title: level.name,
                        isSelected: isCurrentModel && level.value == thoughtOpt.currentValue
                    ) {
                        selectModelAndThinking(
                            modelOpt: modelOpt,
                            modelValue: modelChoice.value,
                            thoughtOpt: thoughtOpt,
                            thoughtValue: level.value
                        )
                    }
                }
                return .submenu(
                    title: modelChoice.name,
                    isSelected: isCurrentModel,
                    children: children
                )
            }
        }
        if let modelOpt {
            return modelOpt.options.map { choice in
                .action(title: choice.name, isSelected: choice.value == modelOpt.currentValue) {
                    selectOption(configId: modelOpt.id, value: choice.value)
                }
            }
        }
        if let thoughtOpt {
            return thoughtOpt.options.map { level in
                .action(title: level.name, isSelected: level.value == thoughtOpt.currentValue) {
                    selectOption(configId: thoughtOpt.id, value: level.value)
                }
            }
        }
        return []
    }
    #endif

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
                        .stroke(
                            ratio > 0.8 ? Color.orange : Color.accentColor,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 12, height: 12)

                Text("\(pct)%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            .help("Context window: \(usage.used) / \(usage.size) tokens")
        }
    }

    @ViewBuilder
    private var permissionModeMenu: some View {
        let modeOpt = classifiedConfig.mode
        let fallbackModes = summary?.modes

        if modeOpt != nil || (fallbackModes?.availableModes.isEmpty == false) {
            #if os(macOS)
            MacAnchoredMenuButton(placement: .aboveLeading, items: {
                if let modeOpt {
                    return modeOpt.options.map { choice in
                        .action(title: choice.name, isSelected: choice.value == modeOpt.currentValue) {
                            selectOption(configId: modeOpt.id, value: choice.value)
                        }
                    }
                } else if let fallbackModes {
                    return fallbackModes.availableModes.map { mode in
                        .action(title: mode.name, isSelected: mode.id == fallbackModes.currentModeId) {
                            selectSessionMode(mode.id)
                        }
                    }
                }
                return []
            }) {
                permissionTriggerLabel
            }
            .disabled(!isHostOnline)
            .help("Permission mode")
            #else
            Menu {
                if let modeOpt {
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
                } else if let fallbackModes {
                    ForEach(fallbackModes.availableModes) { mode in
                        Button {
                            selectSessionMode(mode.id)
                        } label: {
                            HStack {
                                Text(mode.name)
                                if mode.id == fallbackModes.currentModeId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                permissionTriggerLabel
            }
            .buttonStyle(.plain)
            .disabled(!isHostOnline)
            #endif
        }
    }

    private var permissionTriggerLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "shield")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            #if os(iOS)
            if sizeClass == .regular {
                Text(activeModeLabel ?? "Mode").font(.caption).lineLimit(1)
            }
            #else
            Text(activeModeLabel ?? "Mode")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
            #endif
        }
        .padding(.horizontal, 6)
        #if os(iOS)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel("Permission mode")
        .accessibilityValue(activeModeLabel ?? "Mode")
        #else
        .frame(minHeight: 28)
        #endif
        .contentShape(Capsule())
    }

    private var voiceInputButton: some View {
        Button {
            if !dictation.isRecording {
                let existing = draft.text.trimmingCharacters(in: .newlines)
                dictationPrefix = existing.isEmpty ? "" : existing + " "
            }
            dictation.toggle { spoken in
                draft.text = dictationPrefix + spoken
            }
        } label: {
            Image(systemName: dictation.isRecording ? "mic.fill" : "mic")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(dictation.isRecording ? Color.white : Color.secondary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(dictation.isRecording ? Color.red : Color.clear)
                )
                #if os(iOS)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.plain)
        .disabled(!isHostOnline)
        .accessibilityLabel(dictation.isRecording ? "Stop voice input" : "Voice dictation")
        .help(dictation.isRecording ? "Stop voice input" : "Voice dictation")
    }

    private var sendButton: some View {
        Button(action: sendPrompt) {
            Image(systemName: isRunning ? "arrow.triangle.turn.up.right" : "arrow.up")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(canSend ? (scheme == .dark ? Color.black : Color.white) : Color.secondary)
                .frame(width: 32, height: 32)
                .background(canSend ? Color.primary : Color.primary.opacity(0.12), in: Circle())
                #if os(iOS)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel(isRunning ? "Steer current turn" : "Send message")
        .disabled(!canSend)
        .help(isRunning ? "Steer current turn" : "Send message")
    }

    private func sendPrompt() {
        if dictation.isRecording {
            dictation.stop()
        }
        guard canSend else { return }
        let original = draft.text
        let prompt = trimmedDraft
        let outgoingAttachments = draft.attachments

        draft.text = ""
        draft.attachments = []
        draft.errorText = nil
        draft.isSending = true
        Task {
            do {
                try await manager.sendPrompt(
                    to: scopedId,
                    text: prompt,
                    attachments: outgoingAttachments
                )
            } catch {
                draft.text = draft.text.isEmpty ? original : original + "\n" + draft.text
                draft.attachments.insert(contentsOf: outgoingAttachments, at: 0)
                draft.errorText = error.localizedDescription
            }
            draft.isSending = false
        }
    }

    private func cancelTurn() {
        Task {
            do {
                try await manager.cancelSession(scopedId)
            } catch {
                draft.errorText = error.localizedDescription
            }
        }
    }

    private func selectOption(configId: String, value: String) {
        Task {
            do {
                try await manager.setConfigOption(on: scopedId, configId: configId, value: value)
            } catch {
                draft.errorText = error.localizedDescription
            }
        }
    }

    private func selectModelAndThinking(
        modelOpt: ConfigOption?,
        modelValue: String?,
        thoughtOpt: ConfigOption?,
        thoughtValue: String?
    ) {
        guard !applyingModel else { return }
        applyingModel = true
        Task {
            defer { applyingModel = false }
            do {
                var latestOptions = summary?.configOptions ?? []
                if let modelOpt, let modelValue, modelValue != modelOpt.currentValue {
                    latestOptions = try await manager.setConfigOption(
                        on: scopedId,
                        configId: modelOpt.id,
                        value: modelValue
                    )
                }
                if let thoughtOpt, let thoughtValue,
                    let updatedThought = latestOptions.first(where: { $0.id == thoughtOpt.id }),
                    updatedThought.options.contains(where: { $0.value == thoughtValue }),
                    updatedThought.currentValue != thoughtValue
                {
                    try await manager.setConfigOption(
                        on: scopedId,
                        configId: thoughtOpt.id,
                        value: thoughtValue
                    )
                }
            } catch {
                draft.errorText = error.localizedDescription
            }
        }
    }

    private func selectSessionMode(_ modeId: String) {
        Task {
            do {
                try await manager.setMode(on: scopedId, modeId: modeId)
            } catch {
                draft.errorText = error.localizedDescription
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
        draft.attachments.append(contentsOf: added)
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
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch {
                    draft.errorText = error.localizedDescription
                    continue
                }
                let utType = UTType(filenameExtension: url.pathExtension)
                let isImage = utType?.conforms(to: .image) ?? false
                let mime = utType?.preferredMIMEType ?? (isImage ? "image/png" : "application/octet-stream")
                draft.attachments.append(
                    PromptAttachment(
                        filename: url.lastPathComponent,
                        mimeType: mime,
                        data: data,
                        isImage: isImage
                    )
                )
            }
        case .failure(let err):
            draft.errorText = err.localizedDescription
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
                draft.attachments.append(att)
            }
        }
    }
    #endif
}

#if os(iOS)
private struct ModelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let model: ConfigOption?
    let thought: ConfigOption?
    let online: Bool
    let apply: (String?, String?) -> Void

    @State private var selectedModel: String?
    @State private var selectedThought: String?

    var body: some View {
        NavigationStack {
            List {
                if let thought {
                    if !dynamicTypeSize.isAccessibilitySize, thought.options.count <= 4,
                        thought.options.allSatisfy({ $0.name.count <= 8 })
                    {
                        Section("Reasoning") {
                            Picker(
                                "Reasoning",
                                selection: Binding(
                                    get: { selectedThought ?? thought.currentValue },
                                    set: { selectedThought = $0 }
                                )
                            ) {
                                ForEach(thought.options) { choice in
                                    Text(choice.name).tag(choice.value)
                                }
                            }
                            .pickerStyle(.segmented)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        choices("Reasoning", option: thought, selection: $selectedThought)
                    }
                }
                if let model {
                    choices("Model", option: model, selection: $selectedModel)
                }
            }
            .navigationTitle("Model and reasoning")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        apply(selectedModel, selectedThought ?? thought?.currentValue)
                        dismiss()
                    }
                    .disabled(!online || !hasChanges)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var hasChanges: Bool {
        if let selectedModel, model?.options.contains(where: { $0.value == selectedModel }) != true { return false }
        if let selectedThought, thought?.options.contains(where: { $0.value == selectedThought }) != true {
            return false
        }
        return (selectedModel ?? model?.currentValue) != model?.currentValue
            || (selectedThought ?? thought?.currentValue) != thought?.currentValue
    }

    private func choices(_ title: LocalizedStringKey, option: ConfigOption, selection: Binding<String?>) -> some View {
        Section(title) {
            ForEach(option.options) { choice in
                let checked = choice.value == (selection.wrappedValue ?? option.currentValue)
                Button {
                    selection.wrappedValue = choice.value
                } label: {
                    HStack {
                        Text(choice.name).foregroundStyle(.primary)
                        Spacer()
                        if checked {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(checked ? .isSelected : [])
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            }
        }
    }
}
#endif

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
private struct ComposerGlass: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency {
            let tint = scheme == .dark ? Color.black.opacity(0.4) : Color.white.opacity(0.28)
            content.glassEffect(.clear.tint(tint), in: RoundedRectangle(cornerRadius: 26))
        } else {
            content.relativityGlassCard(cornerRadius: 26)
        }
    }
}

private final class ComposerMacTextView: NSTextView {
    var onPaste: ((NSPasteboard) -> Bool)?

    override func paste(_ sender: Any?) {
        if isEditable, !hasMarkedText(), onPaste?(.general) == true { return }
        super.paste(sender)
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(paste(_:)), isEditable, !hasMarkedText(),
           NSPasteboard.general.availableType(from: [.png, .tiff, .fileURL]) != nil {
            return true
        }
        return super.validateMenuItem(menuItem)
    }

    var placeholderText: String = "" {
        didSet {
            if oldValue != placeholderText {
                needsDisplay = true
            }
        }
    }
    var onLayoutRelevantChange: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() && !placeholderText.isEmpty {
            let activeFont = font ?? .systemFont(ofSize: 14)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: activeFont,
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            NSAttributedString(string: placeholderText, attributes: attrs).draw(at: textContainerOrigin)
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
        onLayoutRelevantChange?()
    }

    override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
        onLayoutRelevantChange?()
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onLayoutRelevantChange?()
    }
}

private struct AutoGrowingMacTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let placeholder: String
    let fontSize: CGFloat
    let isEditable: Bool
    let onPaste: (NSPasteboard) -> Bool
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
        scrollView.contentView.postsFrameChangedNotifications = true

        let textView = ComposerMacTextView()
        textView.onPaste = { [weak coordinator = context.coordinator] board in
            coordinator?.parent.onPaste(board) ?? false
        }
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = ConversationFont.composer(size: fontSize) as NSFont
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.placeholderText = placeholder
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.onLayoutRelevantChange = { [weak coordinator = context.coordinator] in
            coordinator?.recalculateHeight()
        }

        scrollView.documentView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.textView = textView
        context.coordinator.observeResize(of: scrollView.contentView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
            textView.isSelectable = true
        }
        if textView.placeholderText != placeholder {
            textView.placeholderText = placeholder
        }
        if abs((textView.font?.pointSize ?? 14) - fontSize) > 0.1 {
            textView.font = ConversationFont.composer(size: fontSize) as NSFont
            textView.needsDisplay = true
        }
        if textView.string != text && !textView.hasMarkedText() {
            textView.string = text
            textView.needsDisplay = true
        }

        let coordinator = context.coordinator
        DispatchQueue.main.async {
            coordinator.recalculateHeight()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AutoGrowingMacTextView
        weak var scrollView: NSScrollView?
        weak var textView: ComposerMacTextView?
        private var resizeObserver: NSObjectProtocol?

        init(_ parent: AutoGrowingMacTextView) {
            self.parent = parent
        }

        deinit {
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
        }

        func observeResize(of clipView: NSClipView) {
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recalculateHeight()
                }
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? ComposerMacTextView else { return }
            let nextText = textView.string
            if parent.text != nextText {
                parent.text = nextText
            }
            textView.needsDisplay = true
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

            let clipWidth = scrollView.contentView.bounds.width
            let targetWidth = max(clipWidth > 0 ? clipWidth : scrollView.contentSize.width, 120)
            if textContainer.containerSize.width != targetWidth {
                textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
            }
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let extraHeight = layoutManager.extraLineFragmentRect.height
            let textHeight = max(usedRect.height, extraHeight > 0 ? usedRect.maxY : usedRect.height)
            let rawHeight = ceil(textHeight + textView.textContainerInset.height * 2)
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

    @ObservationIgnored private lazy var recognizer = SFSpeechRecognizer()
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
