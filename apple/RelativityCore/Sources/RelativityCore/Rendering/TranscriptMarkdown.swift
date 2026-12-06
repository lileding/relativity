import MarkdownUI
import SwiftUI

public struct TranscriptMarkdown: View {
    public let text: String
    public let onCopyCode: (String) -> Void

    public init(text: String, onCopyCode: @escaping (String) -> Void) {
        self.text = text
        self.onCopyCode = onCopyCode
    }

    public var body: some View {
        Markdown(text)
            .markdownTheme(Self.makeTheme(onCopyCode: onCopyCode))
            .textSelection(.enabled)
    }

    private static func makeTheme(onCopyCode: @escaping (String) -> Void) -> Theme {
        #if os(macOS)
        let proseFontSize: CGFloat = 15
        let cellMaxWidth: CGFloat = 280
        #else
        let cellMaxWidth: CGFloat = 220
        #endif

        return Theme()
            .text {
                ForegroundColor(.primary)
                BackgroundColor(nil)
                #if os(macOS)
                FontSize(proseFontSize)
                #endif
            }
            .code {
                FontFamilyVariant(.monospaced)
                FontSize(.em(0.92))
                ForegroundColor(.primary)
                BackgroundColor(Color.primary.opacity(0.06))
            }
            .strong {
                FontWeight(.semibold)
            }
            .link {
                ForegroundColor(.accentColor)
            }
            .heading1 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.15))
                    .markdownMargin(top: 18, bottom: 6)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        #if os(macOS)
                        FontSize(23)
                        #else
                        FontSize(.em(1.45))
                        #endif
                    }
            }
            .heading2 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.15))
                    .markdownMargin(top: 18, bottom: 6)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        #if os(macOS)
                        FontSize(19)
                        #else
                        FontSize(.em(1.25))
                        #endif
                    }
            }
            .heading3 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.15))
                    .markdownMargin(top: 16, bottom: 6)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        #if os(macOS)
                        FontSize(16)
                        #else
                        FontSize(.em(1.1))
                        #endif
                    }
            }
            .heading4 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.15))
                    .markdownMargin(top: 14, bottom: 4)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        #if os(macOS)
                        FontSize(15)
                        #endif
                    }
            }
            .paragraph { configuration in
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.26))
                    .markdownMargin(top: 0, bottom: 10)
            }
            .blockquote { configuration in
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.accentColor.opacity(0.6))
                        .frame(width: 3)
                    configuration.label
                        .markdownTextStyle {
                            ForegroundColor(.secondary)
                        }
                        .padding(.leading, 12)
                }
                .fixedSize(horizontal: false, vertical: true)
                .markdownMargin(top: 4, bottom: 10)
            }
            .listItem { configuration in
                configuration.label
                    .markdownMargin(top: 4, bottom: 0)
            }
            .codeBlock { configuration in
                RelativityCodeBlockView(configuration: configuration, onCopy: onCopyCode)
                    .markdownMargin(top: 4, bottom: 12)
            }
            .table { configuration in
                RelativityTableContainerView(configuration: configuration)
                    .markdownMargin(top: 6, bottom: 12)
            }
            .tableCell { configuration in
                configuration.label
                    .markdownTextStyle {
                        if configuration.row == 0 {
                            FontWeight(.semibold)
                        }
                        #if os(macOS)
                        FontSize(14)
                        #else
                        FontSize(.em(0.94))
                        #endif
                        BackgroundColor(nil)
                    }
                    .relativeLineSpacing(.em(0.22))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: cellMaxWidth)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .thematicBreak {
                Divider()
                    .markdownMargin(top: 14, bottom: 14)
            }
    }
}

private struct RelativityTableContainerView: View {
    @Environment(\.displayScale) private var displayScale
    let configuration: BlockConfiguration

    private var hairlineWidth: CGFloat {
        1.0 / max(displayScale, 1.0)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .markdownTableBorderStyle(
                    TableBorderStyle(.allBorders, color: Color.primary.opacity(0.14), strokeStyle: StrokeStyle(lineWidth: hairlineWidth))
                )
                .markdownTableBackgroundStyle(
                    .alternatingRows(Color.clear, Color.primary.opacity(0.025), header: Color.primary.opacity(0.06))
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: hairlineWidth)
        )
    }
}

private struct RelativityCodeBlockView: View {
    @Environment(\.displayScale) private var displayScale
    let configuration: CodeBlockConfiguration
    let onCopy: (String) -> Void
    @State private var copied = false

    private var hairlineWidth: CGFloat {
        1.0 / max(displayScale, 1.0)
    }

    private var languageLabel: String {
        let trimmed = configuration.language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "code" : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(languageLabel)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onCopy(configuration.content)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.04))

            Divider()
                .opacity(0.5)

            ScrollView(.horizontal, showsIndicators: true) {
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.22))
                    .markdownTextStyle {
                        FontFamilyVariant(.monospaced)
                        #if os(macOS)
                        FontSize(13)
                        #else
                        FontSize(.em(0.88))
                        #endif
                        BackgroundColor(nil)
                    }
                    .padding(12)
            }
        }
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: hairlineWidth)
        )
    }
}
