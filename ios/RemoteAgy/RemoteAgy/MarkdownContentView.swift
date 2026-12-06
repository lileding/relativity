import RemoteAgyCore
import SwiftUI
import UIKit

struct MarkdownContentView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(MarkdownParser.parse(markdown)) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineMarkdownText(text)
                        .font(headingFont(for: level))
                        .fontWeight(.bold)
                        .padding(.top, 2)
                case .codeBlock(_, let language, let code):
                    CodeBlockCard(language: language, code: code)
                case .quote(_, let text):
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.secondary.opacity(0.5))
                            .frame(width: 3)
                        inlineMarkdownText(text)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                case .listItem(_, let bullet, let text):
                    HStack(alignment: .top, spacing: 8) {
                        Text(bullet)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                        inlineMarkdownText(text)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .paragraph(_, let text):
                    inlineMarkdownText(text)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .title3
        case 2: return .headline
        default: return .subheadline
        }
    }

    @ViewBuilder
    private func inlineMarkdownText(_ raw: String) -> some View {
        if let attr = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attr)
                .textSelection(.enabled)
        } else {
            Text(raw)
                .textSelection(.enabled)
        }
    }
}

private struct CodeBlockCard: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language?.isEmpty == false ? language! : "code")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(copied ? .green : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(uiColor: .tertiarySystemBackground))

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.quaternary, lineWidth: 1)
        )
    }
}
