import MarkdownUI
import SwiftUI

private struct TranscriptCopyCodeKey: EnvironmentKey {
    static let defaultValue: (String) -> Void = { _ in }
}

private struct TranscriptFontScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

private extension EnvironmentValues {
    var transcriptCopyCode: (String) -> Void {
        get { self[TranscriptCopyCodeKey.self] }
        set { self[TranscriptCopyCodeKey.self] = newValue }
    }

    var transcriptFontScale: CGFloat {
        get { self[TranscriptFontScaleKey.self] }
        set { self[TranscriptFontScaleKey.self] = newValue }
    }
}

private final class CacheBox<Value> {
    let value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor
private enum MarkdownContentCache {
    private static let cache: NSCache<NSString, CacheBox<MarkdownContent>> = {
        let c = NSCache<NSString, CacheBox<MarkdownContent>>()
        c.countLimit = 256
        return c
    }()

    static func content(for text: String) -> MarkdownContent {
        let key = text as NSString
        if let hit = cache.object(forKey: key) {
            return hit.value
        }
        let parsed = MarkdownContent(text)
        cache.setObject(CacheBox(parsed), forKey: key)
        return parsed
    }
}

@MainActor
private enum ParsedGFMTableCache {
    private static let cache: NSCache<NSString, CacheBox<ParsedGFMTable?>> = {
        let c = NSCache<NSString, CacheBox<ParsedGFMTable?>>()
        c.countLimit = 128
        return c
    }()

    static func table(for markdown: String) -> ParsedGFMTable? {
        let key = markdown as NSString
        if let hit = cache.object(forKey: key) {
            return hit.value
        }
        let parsed = GFMTableParser.parse(markdown)
        cache.setObject(CacheBox(parsed), forKey: key)
        return parsed
    }
}

@MainActor
private enum InlineCellTextCache {
    private static let cache: NSCache<NSString, CacheBox<AttributedString>> = {
        let c = NSCache<NSString, CacheBox<AttributedString>>()
        c.countLimit = 1024
        return c
    }()

    static func attributedString(for raw: String, isHeader: Bool, fontScale: CGFloat) -> AttributedString {
        let trimmed = raw.isEmpty ? " " : raw
        let scalePct = Int((fontScale * 100).rounded())
        let key = "\(isHeader ? "H" : "B"):\(scalePct):\(trimmed)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit.value
        }

        let built: AttributedString
        if var parsed = try? AttributedString(
            markdown: trimmed,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            for run in parsed.runs {
                if run.inlinePresentationIntent?.contains(.code) == true {
                    #if os(macOS)
                    parsed[run.range].font = .system(size: 12.5 * fontScale, design: .monospaced)
                    #else
                    parsed[run.range].font = .callout.monospaced()
                    #endif
                    parsed[run.range].backgroundColor = Color.primary.opacity(0.06)
                }
                if run.link != nil {
                    parsed[run.range].foregroundColor = .accentColor
                }
            }
            built = parsed
        } else {
            built = AttributedString(trimmed)
        }

        cache.setObject(CacheBox(built), forKey: key)
        return built
    }
}

@MainActor
private enum TranscriptThemeCache {
    private static var themes: [Int: Theme] = [:]

    static func theme(forScale scale: CGFloat) -> Theme {
        let key = Int((scale * 100).rounded())
        if let cached = themes[key] {
            return cached
        }
        let built = makeTheme(scale: scale)
        themes[key] = built
        return built
    }

    private static func makeTheme(scale: CGFloat) -> Theme {
        #if os(macOS)
        let proseFontSize: CGFloat = 15 * scale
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
                        FontSize(23 * scale)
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
                        FontSize(19 * scale)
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
                        FontSize(16 * scale)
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
                        FontSize(15 * scale)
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
                RelativityCodeBlockView(configuration: configuration)
                    .markdownMargin(top: 4, bottom: 12)
            }
            .table { configuration in
                RelativityGFMTableView(
                    markdown: configuration.content.renderMarkdown(),
                    fallbackLabel: configuration.label
                )
                .markdownMargin(top: 6, bottom: 12)
            }
            .thematicBreak {
                Divider()
                    .markdownMargin(top: 14, bottom: 14)
            }
    }
}

public struct TranscriptMarkdown: View, Equatable {
    public let text: String
    public let fontScale: CGFloat
    public let onCopyCode: (String) -> Void

    public init(text: String, fontScale: CGFloat = 1.0, onCopyCode: @escaping (String) -> Void) {
        self.text = text
        self.fontScale = fontScale
        self.onCopyCode = onCopyCode
    }

    public static func == (lhs: TranscriptMarkdown, rhs: TranscriptMarkdown) -> Bool {
        lhs.text == rhs.text
            && Int((lhs.fontScale * 100).rounded()) == Int((rhs.fontScale * 100).rounded())
    }

    public var body: some View {
        let clampedScale = min(max(fontScale, 0.75), 1.75)
        Markdown(MarkdownContentCache.content(for: text))
            .markdownTheme(TranscriptThemeCache.theme(forScale: clampedScale))
            .environment(\.transcriptCopyCode, onCopyCode)
            .environment(\.transcriptFontScale, clampedScale)
            .textSelection(.enabled)
    }
}

struct ParsedGFMTable: Equatable {
    let alignments: [HorizontalAlignment]
    let rows: [[String]]

    var columnCount: Int { alignments.count }
    var rowCount: Int { rows.count }
}

enum GFMTableParser {
    static func parse(_ rawMarkdown: String) -> ParsedGFMTable? {
        let lines = rawMarkdown
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard lines.count >= 2 else { return nil }

        let headerCells = splitRow(lines[0])
        let delimiterCells = splitRow(lines[1])
        guard !headerCells.isEmpty,
              delimiterCells.count == headerCells.count,
              delimiterCells.allSatisfy(isDelimiterCell) else {
            return nil
        }

        let alignments = delimiterCells.map(parseAlignment)
        let colCount = alignments.count

        var rows: [[String]] = [normalizeRow(headerCells, count: colCount)]
        for line in lines.dropFirst(2) {
            let cells = splitRow(line)
            if !cells.isEmpty {
                rows.append(normalizeRow(cells, count: colCount))
            }
        }
        return ParsedGFMTable(alignments: alignments, rows: rows)
    }

    private static func normalizeRow(_ cells: [String], count: Int) -> [String] {
        if cells.count == count {
            return cells
        }
        if cells.count > count {
            return Array(cells.prefix(count))
        }
        return cells + Array(repeating: "", count: count - cells.count)
    }

    private static func isDelimiterCell(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        var body = trimmed
        if body.hasPrefix(":") { body.removeFirst() }
        if body.hasSuffix(":") { body.removeLast() }
        return !body.isEmpty && body.allSatisfy { $0 == "-" }
    }

    private static func parseAlignment(_ raw: String) -> HorizontalAlignment {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let left = trimmed.hasPrefix(":")
        let right = trimmed.hasSuffix(":")
        if left && right { return .center }
        if right { return .trailing }
        return .leading
    }

    private static func splitRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed.removeFirst()
        }
        if trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|") {
            trimmed.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var inBackticks = false
        var escaped = false

        for ch in trimmed {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "`" {
                inBackticks.toggle()
                current.append(ch)
                continue
            }
            if ch == "|" && !inBackticks {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

private struct RelativityGFMTableView: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.transcriptFontScale) private var fontScale

    let markdown: String
    let fallbackLabel: BlockConfiguration.Label

    private var hairlineWidth: CGFloat {
        1.0 / max(displayScale, 1.0)
    }

    private var parsedTable: ParsedGFMTable? {
        ParsedGFMTableCache.table(for: markdown)
    }

    var body: some View {
        if let table = parsedTable, table.columnCount > 0, table.rowCount > 0 {
            ScrollView(.horizontal, showsIndicators: true) {
                decoratedTable(table: table, scrollable: true)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .fixedSize(horizontal: false, vertical: true)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: hairlineWidth)
            )
        } else {
            ScrollView(.horizontal, showsIndicators: true) {
                fallbackLabel
                    .fixedSize(horizontal: false, vertical: true)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func decoratedTable(table: ParsedGFMTable, scrollable: Bool) -> some View {
        ExplicitTableLayout(
            rowCount: table.rowCount,
            columnCount: table.columnCount,
            alignments: table.alignments,
            borderWidth: hairlineWidth,
            scrollable: scrollable,
            fontScale: fontScale
        ) {
            ForEach(0..<table.rowCount, id: \.self) { row in
                Rectangle()
                    .fill(rowBackgroundColor(row: row))
            }

            ForEach(0..<table.rowCount, id: \.self) { row in
                ForEach(0..<table.columnCount, id: \.self) { col in
                    TableCellContentView(
                        text: table.rows[row][col],
                        isHeader: row == 0,
                        alignment: table.alignments[col],
                        fontScale: fontScale
                    )
                }
            }

            if table.rowCount > 1 {
                ForEach(0..<(table.rowCount - 1), id: \.self) { _ in
                    Rectangle()
                        .fill(Color.primary.opacity(0.14))
                }
            }

            if table.columnCount > 1 {
                ForEach(0..<(table.columnCount - 1), id: \.self) { _ in
                    Rectangle()
                        .fill(Color.primary.opacity(0.14))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: hairlineWidth)
        )
    }

    private func rowBackgroundColor(row: Int) -> Color {
        if row == 0 {
            return Color.primary.opacity(0.06)
        }
        return row % 2 == 1 ? Color.clear : Color.primary.opacity(0.025)
    }
}

private struct TableCellContentView: View {
    let text: String
    let isHeader: Bool
    let alignment: HorizontalAlignment
    let fontScale: CGFloat

    private var textAlignment: TextAlignment {
        switch alignment {
        case .center: return .center
        case .trailing: return .trailing
        default: return .leading
        }
    }

    private var cellFont: Font {
        #if os(macOS)
        return .system(size: 14 * fontScale, weight: isHeader ? .semibold : .regular)
        #else
        return isHeader ? .callout.weight(.semibold) : .callout
        #endif
    }

    var body: some View {
        Text(InlineCellTextCache.attributedString(for: text, isHeader: isHeader, fontScale: fontScale))
            .font(cellFont)
            .foregroundStyle(.primary)
            .lineSpacing(3)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .textSelection(.enabled)
    }
}

private struct ExplicitTableLayout: Layout {
    let rowCount: Int
    let columnCount: Int
    let alignments: [HorizontalAlignment]
    let borderWidth: CGFloat
    let scrollable: Bool
    let fontScale: CGFloat

    struct TableMetrics {
        let columnWidths: [CGFloat]
        let rowHeights: [CGFloat]
        let totalWidth: CGFloat
        let totalHeight: CGFloat
    }

    struct Cache {
        var naturalWidths: [CGFloat] = []
        var lastProposedWidth: CGFloat? = nil
        var lastMetrics: TableMetrics? = nil
        var lastFontScale: CGFloat = 1.0
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(
            naturalWidths: computeNaturalWidths(subviews: subviews),
            lastFontScale: fontScale
        )
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        if cache.naturalWidths.count != columnCount || abs(cache.lastFontScale - fontScale) > 0.001 {
            cache.naturalWidths = computeNaturalWidths(subviews: subviews)
            cache.lastFontScale = fontScale
        }
        cache.lastProposedWidth = nil
        cache.lastMetrics = nil
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        let metrics = cachedMetrics(proposedWidth: proposal.width, subviews: subviews, cache: &cache)
        return CGSize(width: metrics.totalWidth, height: metrics.totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        let metrics = cachedMetrics(proposedWidth: bounds.width, subviews: subviews, cache: &cache)
        let rowDividerStart = rowCount + rowCount * columnCount
        let colDividerStart = rowDividerStart + max(0, rowCount - 1)

        var yCursor = bounds.minY + borderWidth
        for row in 0..<rowCount {
            let rowHeight = metrics.rowHeights[row]
            if row < subviews.count {
                subviews[row].place(
                    at: CGPoint(x: bounds.minX, y: yCursor),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: metrics.totalWidth, height: rowHeight)
                )
            }

            var xCursor = bounds.minX + borderWidth
            for col in 0..<columnCount {
                let colWidth = metrics.columnWidths[col]
                let cellIndex = rowCount + row * columnCount + col
                if cellIndex < subviews.count {
                    let align = col < alignments.count ? alignments[col] : .leading
                    let (anchor, anchorX): (UnitPoint, CGFloat) = {
                        switch align {
                        case .center:
                            return (.top, xCursor + colWidth / 2)
                        case .trailing:
                            return (.topTrailing, xCursor + colWidth)
                        default:
                            return (.topLeading, xCursor)
                        }
                    }()
                    subviews[cellIndex].place(
                        at: CGPoint(x: anchorX, y: yCursor),
                        anchor: anchor,
                        proposal: ProposedViewSize(width: colWidth, height: nil)
                    )
                }
                xCursor += colWidth + borderWidth
            }

            if row < rowCount - 1 {
                let divIndex = rowDividerStart + row
                if divIndex < subviews.count {
                    subviews[divIndex].place(
                        at: CGPoint(x: bounds.minX, y: yCursor + rowHeight),
                        anchor: .topLeading,
                        proposal: ProposedViewSize(width: metrics.totalWidth, height: borderWidth)
                    )
                }
            }
            yCursor += rowHeight + borderWidth
        }

        if columnCount > 1 {
            var xDivider = bounds.minX + borderWidth
            for col in 0..<(columnCount - 1) {
                xDivider += metrics.columnWidths[col]
                let divIndex = colDividerStart + col
                if divIndex < subviews.count {
                    subviews[divIndex].place(
                        at: CGPoint(x: xDivider, y: bounds.minY),
                        anchor: .topLeading,
                        proposal: ProposedViewSize(width: borderWidth, height: metrics.totalHeight)
                    )
                }
                xDivider += borderWidth
            }
        }
    }

    private func computeNaturalWidths(subviews: Subviews) -> [CGFloat] {
        guard rowCount > 0, columnCount > 0 else { return [] }
        #if os(macOS)
        let minColWidth: CGFloat = 88
        let maxNaturalColWidth: CGFloat = 380
        #else
        let minColWidth: CGFloat = 78
        let maxNaturalColWidth: CGFloat = 260
        #endif

        var natural = Array(repeating: minColWidth, count: columnCount)
        for row in 0..<rowCount {
            for col in 0..<columnCount {
                let idx = rowCount + row * columnCount + col
                guard idx < subviews.count else { continue }
                let intrinsic = ceil(subviews[idx].sizeThatFits(.unspecified).width)
                natural[col] = max(natural[col], min(intrinsic, maxNaturalColWidth))
            }
        }
        return natural
    }

    private func cachedMetrics(
        proposedWidth: CGFloat?,
        subviews: Subviews,
        cache: inout Cache
    ) -> TableMetrics {
        if cache.naturalWidths.count != columnCount {
            cache.naturalWidths = computeNaturalWidths(subviews: subviews)
        }
        if let existing = cache.lastMetrics, cache.lastProposedWidth == proposedWidth {
            return existing
        }
        let metrics = computeMetrics(
            proposedWidth: proposedWidth,
            subviews: subviews,
            natural: cache.naturalWidths
        )
        cache.lastProposedWidth = proposedWidth
        cache.lastMetrics = metrics
        return metrics
    }

    private func computeMetrics(
        proposedWidth: CGFloat?,
        subviews: Subviews,
        natural: [CGFloat]
    ) -> TableMetrics {
        guard rowCount > 0, columnCount > 0 else {
            return TableMetrics(columnWidths: [], rowHeights: [], totalWidth: 0, totalHeight: 0)
        }

        #if os(macOS)
        let minFloorCap: CGFloat = 144
        let scrollableMaxColWidth: CGFloat = 280
        #else
        let minFloorCap: CGFloat = 116
        let scrollableMaxColWidth: CGFloat = 220
        #endif

        let floorWidths = natural.map { min($0, minFloorCap) }
        let borderTotal = CGFloat(columnCount + 1) * borderWidth
        let minTotalWidth = floorWidths.reduce(0, +) + borderTotal
        let naturalTotalWidth = natural.reduce(0, +) + borderTotal

        let columnWidths: [CGFloat]
        if scrollable {
            columnWidths = (0..<columnCount).map { col in
                min(max(natural[col], floorWidths[col]), scrollableMaxColWidth)
            }
        } else if let avail = proposedWidth, avail.isFinite {
            if avail <= minTotalWidth {
                columnWidths = floorWidths
            } else if avail >= naturalTotalWidth {
                let extra = avail - naturalTotalWidth
                let sumNatural = max(natural.reduce(0, +), 1)
                columnWidths = natural.map { w in
                    floor(w + extra * (w / sumNatural))
                }
            } else {
                let targetInner = avail - borderTotal
                columnWidths = distributeProportionally(
                    targetTotal: targetInner,
                    weights: natural,
                    floors: floorWidths
                )
            }
        } else {
            // Probed with .unspecified by ViewThatFits: report minimum readable width so fitting tables don't trigger scrollbars.
            columnWidths = floorWidths
        }

        var rowHeights = Array(repeating: CGFloat(32), count: rowCount)
        for row in 0..<rowCount {
            var maxH: CGFloat = 32
            for col in 0..<columnCount {
                let idx = rowCount + row * columnCount + col
                guard idx < subviews.count else { continue }
                let measured = subviews[idx].sizeThatFits(
                    ProposedViewSize(width: columnWidths[col], height: nil)
                )
                maxH = max(maxH, ceil(measured.height))
            }
            rowHeights[row] = maxH
        }

        let totalWidth = columnWidths.reduce(0, +) + borderTotal
        let totalHeight = rowHeights.reduce(0, +) + CGFloat(rowCount + 1) * borderWidth
        return TableMetrics(
            columnWidths: columnWidths,
            rowHeights: rowHeights,
            totalWidth: totalWidth,
            totalHeight: totalHeight
        )
    }

    private func distributeProportionally(
        targetTotal: CGFloat,
        weights: [CGFloat],
        floors: [CGFloat]
    ) -> [CGFloat] {
        let floorSum = floors.reduce(0, +)
        let extra = max(0, targetTotal - floorSum)
        let deltas = zip(weights, floors).map { max(0, $0 - $1) }
        let deltaSum = deltas.reduce(0, +)
        guard deltaSum > 0 else {
            return floors
        }
        return zip(floors, deltas).map { floorVal, delta in
            floor(floorVal + extra * (delta / deltaSum))
        }
    }
}

private struct RelativityCodeBlockView: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.transcriptCopyCode) private var onCopy
    @Environment(\.transcriptFontScale) private var fontScale
    let configuration: CodeBlockConfiguration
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
                    #if os(macOS)
                    .font(.system(size: 11 * fontScale, weight: .medium, design: .monospaced))
                    #else
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    #endif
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
                        #if os(macOS)
                        .font(.system(size: 11 * fontScale, weight: .medium))
                        #else
                        .font(.system(size: 11, weight: .medium))
                        #endif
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
                        FontSize(13 * fontScale)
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
