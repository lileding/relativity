import RelativityCore
import SwiftUI

struct MarkdownContentView: View {
    let text: String

    private var blocks: [MarkdownBlock] {
        MarkdownParser.parse(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let content):
                    #if os(macOS)
                    Text(inlineMarkdown(content))
                        .font(headingFont(level))
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .padding(.top, level == 1 ? 6 : 3)
                    #else
                    Text(inlineMarkdown(content))
                        .font(headingFont(level))
                        .fontWeight(.semibold)
                        .textSelection(.enabled)
                        .padding(.top, level == 1 ? 4 : 2)
                    #endif

                case .codeBlock(_, let language, let code):
                    CodeBlockView(language: language, code: code)

                case .quote(_, let content):
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.6))
                            .frame(width: 3)
                        #if os(macOS)
                        Text(inlineMarkdown(content))
                            .font(.system(size: 14))
                            .lineSpacing(3)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        #else
                        Text(inlineMarkdown(content))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        #endif
                    }
                    .padding(.vertical, 2)

                case .listItem(_, let bullet, let content, let indentLevel):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        #if os(macOS)
                        Text(bullet)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(inlineMarkdown(content))
                            .font(.system(size: 14))
                            .lineSpacing(3)
                            .textSelection(.enabled)
                        #else
                        Text(bullet)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(inlineMarkdown(content))
                            .font(.body)
                            .textSelection(.enabled)
                        #endif
                    }
                    .padding(.leading, CGFloat(indentLevel) * 16)

                case .table(_, let headers, let alignments, let rows):
                    MarkdownTableView(
                        headers: headers,
                        alignments: alignments,
                        rows: rows,
                        inlineRenderer: inlineMarkdown
                    )

                case .thematicBreak:
                    Divider()
                        .padding(.vertical, 4)

                case .paragraph(_, let content):
                    #if os(macOS)
                    Text(inlineMarkdown(content))
                        .font(.system(size: 14))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                    #else
                    Text(inlineMarkdown(content))
                        .font(.body)
                        .textSelection(.enabled)
                    #endif
                }
            }
        }
    }

    private func headingFont(_ level: Int) -> Font {
        #if os(macOS)
        switch level {
        case 1: return .system(size: 22, weight: .semibold)
        case 2: return .system(size: 19, weight: .semibold)
        case 3: return .system(size: 16, weight: .semibold)
        default: return .system(size: 14, weight: .semibold)
        }
        #else
        switch level {
        case 1: return .title2.bold()
        case 2: return .title3.weight(.semibold)
        case 3: return .headline
        default: return .subheadline.weight(.semibold)
        }
        #endif
    }

    private func inlineMarkdown(_ raw: String) -> AttributedString {
        guard var attr = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return AttributedString(raw)
        }
        for run in attr.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                #if os(macOS)
                attr[run.range].font = .system(size: 13, design: .monospaced)
                #else
                attr[run.range].font = .system(.callout, design: .monospaced)
                #endif
                attr[run.range].backgroundColor = Color.primary.opacity(0.09)
            }
            if run.link != nil {
                attr[run.range].foregroundColor = .accentColor
            }
        }
        return attr
    }
}

private struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [RelativityCore.TableColumnAlignment]
    let rows: [[String]]
    let inlineRenderer: (String) -> AttributedString

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(headers.indices, id: \.self) { col in
                        let colAlign = col < alignments.count ? alignments[col] : .leading
                        #if os(macOS)
                        Text(inlineRenderer(headers[col]))
                            .font(.system(size: 13, weight: .semibold))
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: 320, alignment: swiftUIAlignment(colAlign))
                            .fixedSize(horizontal: false, vertical: true)
                        #else
                        Text(inlineRenderer(headers[col]))
                            .font(.subheadline.weight(.semibold))
                            .textSelection(.enabled)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: 320, alignment: swiftUIAlignment(colAlign))
                            .fixedSize(horizontal: false, vertical: true)
                        #endif
                    }
                }
                .background(Color.primary.opacity(0.07))

                Divider()

                ForEach(rows.indices, id: \.self) { rowIdx in
                    let row = rows[rowIdx]
                    GridRow {
                        ForEach(headers.indices, id: \.self) { col in
                            let colAlign = col < alignments.count ? alignments[col] : .leading
                            let cellText = col < row.count ? row[col] : ""
                            #if os(macOS)
                            Text(inlineRenderer(cellText))
                                .font(.system(size: 13))
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(maxWidth: 320, alignment: swiftUIAlignment(colAlign))
                                .fixedSize(horizontal: false, vertical: true)
                            #else
                            Text(inlineRenderer(cellText))
                                .font(.callout)
                                .textSelection(.enabled)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(maxWidth: 320, alignment: swiftUIAlignment(colAlign))
                                .fixedSize(horizontal: false, vertical: true)
                            #endif
                        }
                    }
                    .background(rowIdx % 2 == 1 ? Color.primary.opacity(0.025) : Color.clear)

                    if rowIdx < rows.count - 1 {
                        Divider()
                            .opacity(0.6)
                    }
                }
            }
        }
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
    }

    private func swiftUIAlignment(_ alignment: RelativityCore.TableColumnAlignment) -> Alignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

private struct CodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                #if os(macOS)
                Text(language ?? "code")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    PlatformClipboard.copy(code)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                #else
                Text(language ?? "code")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    PlatformClipboard.copy(code)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                #endif
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06))

            ScrollView(.horizontal, showsIndicators: true) {
                #if os(macOS)
                Text(code)
                    .font(.system(size: 13, design: .monospaced))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .padding(10)
                #else
                Text(code)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                #endif
            }
        }
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
        )
    }
}
