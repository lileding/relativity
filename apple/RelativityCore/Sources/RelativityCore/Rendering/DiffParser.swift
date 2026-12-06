import Foundation

public enum DiffLineKind: String, Sendable, Equatable {
    case context
    case addition
    case deletion
    case header
}

public struct DiffLine: Sendable, Equatable, Identifiable {
    public let id: Int
    public let kind: DiffLineKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let text: String
}

public struct DiffHunk: Sendable, Equatable, Identifiable {
    public let id: Int
    public let header: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [DiffLine]
}

public struct DiffFile: Sendable, Equatable, Identifiable {
    public var id: String { displayPath }
    public let oldPath: String?
    public let newPath: String?
    public let hunks: [DiffHunk]

    public var displayPath: String {
        if let newPath, newPath != "/dev/null" {
            return newPath
        }
        return oldPath ?? "unknown"
    }

    public var additionsCount: Int {
        hunks.flatMap(\.lines).filter { $0.kind == .addition }.count
    }

    public var deletionsCount: Int {
        hunks.flatMap(\.lines).filter { $0.kind == .deletion }.count
    }
}

/// Parses Git unified diff output into structured files, hunks, and line numbers.
public enum DiffParser {
    public static func parse(_ unifiedDiff: String) -> [DiffFile] {
        let lines = unifiedDiff.components(separatedBy: .newlines)
        var files: [DiffFile] = []

        var currentOldPath: String?
        var currentNewPath: String?
        var currentHunks: [DiffHunk] = []
        var activeHunkHeader: String?
        var activeOldStart = 0
        var activeOldCount = 0
        var activeNewStart = 0
        var activeNewCount = 0
        var oldLine = 0
        var newLine = 0
        var activeLines: [DiffLine] = []
        var nextLineId = 0
        var nextHunkId = 0
        var sawFileHeader = false

        func flushHunk() {
            guard let header = activeHunkHeader else { return }
            currentHunks.append(DiffHunk(
                id: nextHunkId,
                header: header,
                oldStart: activeOldStart,
                oldCount: activeOldCount,
                newStart: activeNewStart,
                newCount: activeNewCount,
                lines: activeLines
            ))
            nextHunkId += 1
            activeHunkHeader = nil
            activeLines.removeAll()
        }

        func flushFile() {
            flushHunk()
            if sawFileHeader || !currentHunks.isEmpty {
                files.append(DiffFile(
                    oldPath: currentOldPath,
                    newPath: currentNewPath,
                    hunks: currentHunks
                ))
            }
            currentOldPath = nil
            currentNewPath = nil
            currentHunks.removeAll()
            sawFileHeader = false
        }

        for line in lines {
            if line.hasPrefix("diff --git ") {
                flushFile()
                sawFileHeader = true
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                if parts.count >= 4 {
                    currentOldPath = stripGitPrefix(String(parts[2]))
                    currentNewPath = stripGitPrefix(String(parts[3]))
                }
                continue
            }

            if line.hasPrefix("--- ") {
                sawFileHeader = true
                let raw = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                currentOldPath = stripGitPrefix(raw)
                continue
            }

            if line.hasPrefix("+++ ") {
                sawFileHeader = true
                let raw = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                currentNewPath = stripGitPrefix(raw)
                continue
            }

            if line.hasPrefix("@@ ") {
                flushHunk()
                if let parsed = parseHunkRange(line) {
                    activeHunkHeader = line
                    activeOldStart = parsed.oldStart
                    activeOldCount = parsed.oldCount
                    activeNewStart = parsed.newStart
                    activeNewCount = parsed.newCount
                    oldLine = parsed.oldStart
                    newLine = parsed.newStart
                }
                continue
            }

            guard activeHunkHeader != nil else { continue }

            if line.hasPrefix("+") {
                activeLines.append(DiffLine(
                    id: nextLineId,
                    kind: .addition,
                    oldLineNumber: nil,
                    newLineNumber: newLine,
                    text: String(line.dropFirst())
                ))
                nextLineId += 1
                newLine += 1
            } else if line.hasPrefix("-") {
                activeLines.append(DiffLine(
                    id: nextLineId,
                    kind: .deletion,
                    oldLineNumber: oldLine,
                    newLineNumber: nil,
                    text: String(line.dropFirst())
                ))
                nextLineId += 1
                oldLine += 1
            } else if line.hasPrefix(" ") {
                activeLines.append(DiffLine(
                    id: nextLineId,
                    kind: .context,
                    oldLineNumber: oldLine,
                    newLineNumber: newLine,
                    text: String(line.dropFirst())
                ))
                nextLineId += 1
                oldLine += 1
                newLine += 1
            }
        }

        flushFile()
        return files
    }

    private static func stripGitPrefix(_ raw: String) -> String {
        if raw.hasPrefix("a/") || raw.hasPrefix("b/") {
            return String(raw.dropFirst(2))
        }
        return raw
    }

    private static func parseHunkRange(_ line: String) -> (
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int
    )? {
        guard let firstAt = line.range(of: "@@ "),
              let secondAt = line.range(of: " @@", range: firstAt.upperBound..<line.endIndex) else {
            return nil
        }
        let body = line[firstAt.upperBound..<secondAt.lowerBound]
        let parts = body.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2,
              let oldPart = parsePair(String(parts[0].dropFirst())),
              let newPart = parsePair(String(parts[1].dropFirst())) else {
            return nil
        }
        return (oldPart.0, oldPart.1, newPart.0, newPart.1)
    }

    private static func parsePair(_ raw: String) -> (Int, Int)? {
        let comps = raw.split(separator: ",", maxSplits: 1)
        guard let start = comps.first.flatMap({ Int($0) }) else { return nil }
        let count = comps.count > 1 ? (Int(comps[1]) ?? 1) : 1
        return (start, count)
    }
}
