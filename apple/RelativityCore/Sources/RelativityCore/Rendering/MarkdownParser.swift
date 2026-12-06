import Foundation

public enum MarkdownBlock: Equatable, Sendable, Identifiable {
    case heading(id: Int, level: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String)
    case quote(id: Int, text: String)
    case listItem(id: Int, bullet: String, text: String)
    case paragraph(id: Int, text: String)

    public var id: Int {
        switch self {
        case .heading(let id, _, _),
             .codeBlock(let id, _, _),
             .quote(let id, _),
             .listItem(let id, _, _),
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

        for line in lines {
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
                continue
            }

            if inCodeBlock {
                codeLines.append(line)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(id: nextId, level: heading.level, text: heading.text))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                let quoteText = trimmed.hasPrefix("> ") ? String(trimmed.dropFirst(2)) : ""
                blocks.append(.quote(id: nextId, text: quoteText))
                nextId += 1
                continue
            }

            if let item = parseListItem(trimmed) {
                flushParagraph()
                blocks.append(.listItem(id: nextId, bullet: item.bullet, text: item.text))
                nextId += 1
                continue
            }

            paragraphLines.append(line)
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

    private static func parseListItem(_ trimmed: String) -> (bullet: String, text: String)? {
        for prefix in ["- ", "* ", "+ "] {
            if trimmed.hasPrefix(prefix) {
                return ("•", String(trimmed.dropFirst(prefix.count)))
            }
        }
        if let dotIdx = trimmed.firstIndex(of: ".") {
            let numPart = trimmed[..<dotIdx]
            let afterDot = trimmed[trimmed.index(after: dotIdx)...]
            if !numPart.isEmpty, numPart.allSatisfy(\.isNumber), afterDot.hasPrefix(" ") {
                return ("\(numPart).", String(afterDot.dropFirst()))
            }
        }
        return nil
    }
}
