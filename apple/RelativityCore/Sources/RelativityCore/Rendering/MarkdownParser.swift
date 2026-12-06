import Foundation

public enum TableColumnAlignment: String, Equatable, Sendable {
    case leading
    case center
    case trailing
}

public enum MarkdownBlock: Equatable, Sendable, Identifiable {
    case heading(id: Int, level: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String)
    case quote(id: Int, text: String)
    case listItem(id: Int, bullet: String, text: String, indentLevel: Int)
    case table(id: Int, headers: [String], alignments: [TableColumnAlignment], rows: [[String]])
    case thematicBreak(id: Int)
    case paragraph(id: Int, text: String)

    public var id: Int {
        switch self {
        case .heading(let id, _, _),
             .codeBlock(let id, _, _),
             .quote(let id, _),
             .listItem(let id, _, _, _),
             .table(let id, _, _, _),
             .thematicBreak(let id),
             .paragraph(let id, _):
            return id
        }
    }
}

public enum MarkdownParser {
    public static func parse(_ raw: String) -> [MarkdownBlock] {
        let lines = raw.components(separatedBy: .newlines)
        var blocks: [MarkdownBlock] = []
        var nextId = 0

        var inCodeBlock = false
        var codeLang: String?
        var codeLines: [String] = []
        var paragraphLines: [String] = []

        func flushParagraph() {
            let joined = paragraphLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(id: nextId, text: joined))
                nextId += 1
            }
            paragraphLines.removeAll()
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inCodeBlock {
                    blocks.append(.codeBlock(
                        id: nextId,
                        language: codeLang,
                        code: codeLines.joined(separator: "\n")
                    ))
                    nextId += 1
                    inCodeBlock = false
                    codeLang = nil
                    codeLines.removeAll()
                } else {
                    flushParagraph()
                    inCodeBlock = true
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLang = lang.isEmpty ? nil : lang
                }
                i += 1
                continue
            }

            if inCodeBlock {
                codeLines.append(line)
                i += 1
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            if i + 1 < lines.count,
               line.contains("|"),
               let headers = splitTableRow(trimmed),
               let alignments = parseTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces)),
               headers.count == alignments.count,
               (headers.count >= 2 || (trimmed.hasPrefix("|") && trimmed.hasSuffix("|"))) {
                flushParagraph()
                var rows: [[String]] = []
                i += 2
                while i < lines.count {
                    let rowLine = lines[i]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty ||
                        rowTrimmed.hasPrefix("```") ||
                        rowTrimmed.hasPrefix("> ") ||
                        parseHeading(rowTrimmed) != nil ||
                        !rowTrimmed.contains("|") {
                        break
                    }
                    if var cells = splitTableRow(rowTrimmed) {
                        if cells.count < headers.count {
                            cells.append(contentsOf: repeatElement("", count: headers.count - cells.count))
                        } else if cells.count > headers.count {
                            cells = Array(cells.prefix(headers.count))
                        }
                        rows.append(cells)
                    } else {
                        break
                    }
                    i += 1
                }
                blocks.append(.table(id: nextId, headers: headers, alignments: alignments, rows: rows))
                nextId += 1
                continue
            }

            if isThematicBreak(trimmed) {
                flushParagraph()
                blocks.append(.thematicBreak(id: nextId))
                nextId += 1
                i += 1
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(id: nextId, level: heading.level, text: heading.text))
                nextId += 1
                i += 1
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                let quoteText = trimmed.hasPrefix("> ") ? String(trimmed.dropFirst(2)) : ""
                blocks.append(.quote(id: nextId, text: quoteText))
                nextId += 1
                i += 1
                continue
            }

            if let item = parseListItem(line: line, trimmed: trimmed) {
                flushParagraph()
                blocks.append(.listItem(
                    id: nextId,
                    bullet: item.bullet,
                    text: item.text,
                    indentLevel: item.indentLevel
                ))
                nextId += 1
                i += 1
                continue
            }

            paragraphLines.append(line)
            i += 1
        }

        if inCodeBlock {
            blocks.append(.codeBlock(
                id: nextId,
                language: codeLang,
                code: codeLines.joined(separator: "\n")
            ))
        } else {
            flushParagraph()
        }

        return blocks
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first else { return false }
        guard first == "-" || first == "*" || first == "_" else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func splitTableRow(_ trimmed: String) -> [String]? {
        guard trimmed.contains("|") else { return nil }
        var body = Substring(trimmed)
        if body.hasPrefix("|") {
            body = body.dropFirst()
        }
        if body.hasSuffix("|"), !body.hasSuffix("\\|") {
            body = body.dropLast()
        }

        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in body {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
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
        return cells.isEmpty ? nil : cells
    }

    private static func parseTableSeparator(_ trimmed: String) -> [TableColumnAlignment]? {
        guard let cells = splitTableRow(trimmed), !cells.isEmpty else { return nil }
        var alignments: [TableColumnAlignment] = []
        for cell in cells {
            guard !cell.isEmpty else { return nil }
            let leftColon = cell.hasPrefix(":")
            let rightColon = cell.hasSuffix(":")
            var core = Substring(cell)
            if leftColon { core = core.dropFirst() }
            if rightColon && !core.isEmpty { core = core.dropLast() }
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else {
                return nil
            }
            if leftColon && rightColon {
                alignments.append(.center)
            } else if rightColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" {
                level += 1
            } else {
                break
            }
        }
        guard (1...6).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " else { return nil }
        return (level, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func parseListItem(line: String, trimmed: String) -> (bullet: String, text: String, indentLevel: Int)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
            .reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        let indentLevel = min(leadingSpaces / 2, 4)

        for prefix in ["- ", "* ", "+ "] {
            if trimmed.hasPrefix(prefix) {
                return ("•", String(trimmed.dropFirst(prefix.count)), indentLevel)
            }
        }
        if let dotIdx = trimmed.firstIndex(of: ".") {
            let numPart = trimmed[..<dotIdx]
            let afterDot = trimmed[trimmed.index(after: dotIdx)...]
            if !numPart.isEmpty, numPart.allSatisfy(\.isNumber), afterDot.hasPrefix(" ") {
                return ("\(numPart).", String(afterDot.dropFirst()), indentLevel)
            }
        }
        return nil
    }
}
