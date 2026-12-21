import Foundation

/// A small, deliberately conservative parser for Markdown pipe tables in
/// answers. The parser keeps prose and table blocks separate so the answer
/// renderer can lay out cells without showing the Markdown punctuation.
struct AnswerTable: Equatable {
    enum Alignment: Equatable {
        case leading
        case center
        case trailing
    }

    /// The first row is the table heading. Every following row has the same
    /// number of cells as the heading. The separator row is omitted.
    var alignments: [Alignment]
    var rows: [[String]]

    enum Block: Equatable {
        case prose(String)
        case table(AnswerTable)
    }

    private struct Line {
        let text: String
        let raw: String
    }

    private struct DisplayDelimiter {
        let open: String
        let close: String
    }

    private struct TableStart {
        let table: AnswerTable
        let end: Int
    }

    /// Splits a Markdown answer into unchanged prose and recognized tables.
    /// A candidate is only removed from prose after both its heading and
    /// separator have been validated, so malformed tables cannot lose text.
    static func blocks(_ source: String) -> [Block] {
        guard source.contains("|"), source.contains("---") else { return [.prose(source)] }
        let lines = makeLines(source)
        let protected = protectedLines(lines)
        var blocks: [Block] = []
        var prose = ""
        var index = 0

        func flushProse() {
            guard !prose.isEmpty else { return }
            blocks.append(.prose(prose))
            prose.removeAll(keepingCapacity: true)
        }

        while index < lines.count {
            if !protected[index], let match = tableStarting(at: index, lines: lines, protected: protected) {
                flushProse()
                blocks.append(.table(match.table))
                index = match.end
                continue
            }
            prose += lines[index].raw
            index += 1
        }
        flushProse()
        return blocks.isEmpty ? [.prose(source)] : blocks
    }

    private static func makeLines(_ source: String) -> [Line] {
        let pieces = source.components(separatedBy: "\n")
        return pieces.enumerated().map { offset, piece in
            let raw = piece + (offset + 1 < pieces.count ? "\n" : "")
            let text = piece.hasSuffix("\r") ? String(piece.dropLast()) : piece
            return Line(text: text, raw: raw)
        }
    }

    private static func tableStarting(at index: Int, lines: [Line], protected: [Bool]) -> TableStart? {
        guard index + 1 < lines.count, !protected[index + 1],
              lines[index + 1].text.contains("---"),
              let separator = parseRow(lines[index + 1].text),
              let heading = parseRow(lines[index].text),
              heading.count == separator.count, !heading.isEmpty else { return nil }
        let alignments = separator.compactMap(parseAlignment)
        guard alignments.count == heading.count else { return nil }
        var rows = [heading]
        var end = index + 2
        while end < lines.count, !protected[end], let row = parseRow(lines[end].text) {
            rows.append(normalize(row, count: heading.count))
            end += 1
        }
        return TableStart(table: AnswerTable(alignments: alignments, rows: rows), end: end)
    }

    private static func normalize(_ cells: [String], count: Int) -> [String] {
        if cells.count == count { return cells }
        if cells.count < count { return cells + Array(repeating: "", count: count - cells.count) }
        // Keep an overfull row lossless by folding surplus cells into its
        // final displayed cell. The source answer itself remains untouched.
        let prefix = Array(cells.prefix(max(0, count - 1)))
        let suffix = cells.dropFirst(max(0, count - 1)).joined(separator: " | ")
        return prefix + [suffix]
    }

    private static func parseAlignment(_ cell: String) -> Alignment? {
        let value = cell.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let leading = value.first == ":"
        let trailing = value.last == ":"
        let start = leading ? value.index(after: value.startIndex) : value.startIndex
        let end = trailing ? value.index(before: value.endIndex) : value.endIndex
        guard start < end else { return nil }
        let dashes = value[start..<end]
        guard dashes.count >= 3, dashes.allSatisfy({ $0 == "-" }) else { return nil }
        if leading && trailing { return .center }
        if trailing { return .trailing }
        return .leading
    }

    /// Escaped prose pipes are literal. Inside math and code, copy the
    /// original spelling (including LaTeX commands such as `\|`) verbatim.
    private static func parseRow(_ source: String) -> [String]? {
        guard source.contains("|") else { return nil }
        var rest = source[...]
        var cells: [String] = []
        var current = ""
        var close: String?
        while let ch = rest.first {
            if let marker = close {
                if rest.hasPrefix(marker) {
                    current += marker
                    rest = rest.dropFirst(marker.count)
                    close = nil
                } else {
                    current.append(rest.removeFirst())
                    if ch == "\\", marker.hasPrefix("$"), rest.first == "$" {
                        current.append(rest.removeFirst())
                    }
                }
                continue
            }
            if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current.removeAll(keepingCapacity: true)
                rest.removeFirst()
            } else if ch == "\\", let next = rest.dropFirst().first {
                if next == "(" { close = "\\)" }
                if next == "[" { close = "\\]" }
                if next != "|" { current.append(ch) }
                current.append(next)
                rest = rest.dropFirst(2)
            } else if ch == "`" || ch == "$" {
                let marker = ch == "`" ? String(rest.prefix { $0 == ch }) : (rest.hasPrefix("$$") ? "$$" : "$")
                close = marker
                current += marker
                rest = rest.dropFirst(marker.count)
            } else if ch == "<", let br = ["<br>", "<br/>", "<br />"].first(where: { rest.hasPrefix($0) }) {
                current.append("\n")
                rest = rest.dropFirst(br.count)
            } else {
                current.append(rest.removeFirst())
            }
        }
        guard close == nil, !cells.isEmpty else { return nil }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        if cells.first == "" { cells.removeFirst() }
        if cells.last == "" { cells.removeLast() }
        return cells
    }

    private static func protectedLines(_ lines: [Line]) -> [Bool] {
        var result = Array(repeating: false, count: lines.count)
        var fence: String?
        var display: DisplayDelimiter?
        for (index, line) in lines.enumerated() {
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                result[index] = true
                if trimmed.hasPrefix(marker) { fence = nil }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                result[index] = true
                fence = String(trimmed.prefix(3))
                continue
            }
            if let delimiter = display {
                result[index] = true
                if trimmed.contains(delimiter.close) { display = nil }
                continue
            }
            if let delimiter = displayOpening(trimmed) {
                result[index] = true
                if !displayHasClosing(trimmed, delimiter: delimiter) { display = delimiter }
            }
        }
        return result
    }

    private static func displayOpening(_ line: String) -> DisplayDelimiter? {
        if line.hasPrefix("$$") { return DisplayDelimiter(open: "$$", close: "$$") }
        if line.hasPrefix("\\[") { return DisplayDelimiter(open: "\\[", close: "\\]") }
        if line.hasPrefix("\\begin{") {
            let environments = ["equation", "equation*", "align", "align*", "gather", "gather*"]
            let nameStart = line.index(line.startIndex, offsetBy: 7)
            if let end = line[nameStart...].firstIndex(of: "}") {
                let name = String(line[nameStart..<end])
                if environments.contains(name) {
                    return DisplayDelimiter(open: "\\begin{" + name + "}", close: "\\end{" + name + "}")
                }
            }
        }
        return nil
    }

    private static func displayHasClosing(_ line: String, delimiter: DisplayDelimiter) -> Bool {
        guard let first = line.range(of: delimiter.open) else { return false }
        return line.range(of: delimiter.close, range: first.upperBound..<line.endIndex) != nil
    }
}
