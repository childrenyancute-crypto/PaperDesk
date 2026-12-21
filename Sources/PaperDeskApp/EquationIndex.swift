import Foundation
import PDFKit

/// A confirmed location for one numbered display equation in a PDF.
/// Coordinates are in the page's PDF coordinate system.
struct EquationTarget: Equatable, Sendable {
    let pageIndex: Int
    let bounds: CGRect
}

/// Finds numbered display equations without treating every parenthesized
/// number in prose as a navigation target.  The index is intentionally
/// conservative.  A number which is mentioned more than once as a possible
/// display equation is omitted instead of making a guess.
enum EquationIndex {
    private struct Line {
        let text: String
        let bounds: CGRect
    }

    private static let markerExpression = try! NSRegularExpression(
        pattern: #"[（(]\h*((?:[A-Za-z]\h*[.．]\h*)?[0-9]+(?:\h*[.．]\h*[0-9]+)*\h*[A-Za-z]?)\h*[)）]"#)

    // These words almost always indicate a prose sentence.  Short math
    // functions such as exp and lim are deliberately absent from this list.
    private static let proseWords: Set<String> = [
        "an", "and", "are", "as", "at", "be", "been", "by", "can",
        "contributions", "described", "does", "each", "eq", "eqs", "equation", "expansion",
        "fig", "figure", "ref", "reference", "sec", "section", "table",
        "for", "from", "given", "has", "have", "in", "into", "is", "it",
        "its", "may", "more", "new", "of", "on", "only", "or", "our", "over",
        "region", "regions", "result", "see", "shows", "similarly", "that", "the",
        "their", "these", "this", "to", "using", "was", "we", "when", "which",
        "where", "while", "with", "without", "will"
    ]

    /// Builds an equation-number index for the supplied document.
    static func build(document: PDFDocument) -> [String: EquationTarget] {
        var targets: [String: EquationTarget] = [:]
        var duplicates = Set<String>()
        for pageIndex in 0..<document.pageCount {
            if Task.isCancelled { return [:] }
            autoreleasepool {
                guard let page = document.page(at: pageIndex), let raw = page.string, !raw.isEmpty else { return }
                let full = NSRange(location: 0, length: raw.utf16.count)
                guard markerExpression.firstMatch(in: raw, range: full) != nil else { return }
                let lines = makeLines(page: page, range: full)
                let crop = page.bounds(for: .cropBox).standardized
                let columns = PDFPrintedLayout.textColumns(lines.map(\.bounds), crop: crop)
                var printed = [Int: PrintedRows]()
                for (index, line) in lines.enumerated() {
                    let text = line.text as NSString
                    guard let match = endMarker(in: line.text),
                          line.bounds.maxX > crop.minX + crop.width * 0.36 else { continue }
                    let key = text.substring(with: match.range(at: 1)).filter { !$0.isWhitespace }
                        .replacingOccurrences(of: "．", with: ".")
                    guard !duplicates.contains(key), !(key.count == 4 && Int(key) != nil) else { continue }
                    let before = text.substring(to: match.range.location)
                    let separate = before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    guard separate || isMathLike(before) else { continue }
                    var union = line.bounds
                    var start = index
                    while start > 0 && index - start < 48 {
                        let previous = lines[start - 1]
                        guard isMathLike(previous.text),
                              endMarker(in: previous.text) == nil,
                              previous.bounds.minY - union.maxY < 25,
                              union.minY - previous.bounds.maxY < 15 else { break }
                        union = union.union(previous.bounds)
                        start -= 1
                    }
                    guard !separate || start < index, !union.isNull, union.height > 0,
                          union.height <= crop.height * 0.28, union.width > 28 else { continue }
                    let columnIndex = columns.firstIndex { $0.maxX >= line.bounds.maxX } ?? (columns.count - 1)
                    let column = columns[columnIndex]
                    if printed[columnIndex] == nil {
                        printed[columnIndex] = PrintedRows(page: page, lines: lines, crop: crop, column: column)
                    }
                    let bounds = printed[columnIndex]?.bounds(at: line.bounds, crop: column)
                        ?? union.insetBy(dx: -12, dy: -10).intersection(column)
                    guard !bounds.isNull, bounds.width > 0, bounds.height > 0,
                          bounds.maxX - line.bounds.maxX < max(24, crop.width * 0.05) else { continue }
                    if targets.removeValue(forKey: key) != nil {
                        duplicates.insert(key)
                    } else {
                        targets[key] = EquationTarget(pageIndex: pageIndex, bounds: bounds)
                    }
                }
            }
        }
        return targets
    }

    // Text extraction can put the integral sign on the preceding prose line
    // and its subscript *after* the label. Use the text to identify the tag,
    // then measure the printed rows above and below it, including vector ink.
    private struct PrintedRows {
        let rows: [CGRect]
        let prose: Set<Int>
        let tags: Set<Int>

        init?(page: PDFPage, lines: [Line], crop: CGRect, column: CGRect) {
            guard let bands = PDFPrintedLayout.inkBands(page: page, crop: crop, column: column) else { return nil }
            rows = bands
            var stops = Set<Int>(), labels = Set<Int>()
            for line in lines where column.contains(CGPoint(x: line.bounds.midX, y: line.bounds.midY)) {
                if let match = EquationIndex.endMarker(in: line.text),
                   !Self.isProse((line.text as NSString).substring(to: match.range.location)) {
                    labels.insert(Self.closest(to: line.bounds.midY, in: bands))
                } else if Self.isProse(line.text) {
                    // Oversize text boxes often include the next integral.
                    let y = line.bounds.maxY - min(7, line.bounds.height / 2)
                    let i = Self.closest(to: y, in: bands)
                    if bands[i].intersects(line.bounds) { stops.insert(i) }
                }
            }
            tags = labels
            prose = stops.subtracting(labels)
        }

        private static func isProse(_ text: String) -> Bool {
            if text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) { return true }
            let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
                .filter { $0.count > 1 && $0.allSatisfy { $0.isASCII && $0.isLetter } }
            let common = words.filter { EquationIndex.proseWords.contains(String($0)) }
            if common.count >= 2 || words.count >= 5 { return true }
            if text.contains(where: { "=∑∫≡→∈≪±Γ".contains($0) }) { return false }
            return words.contains { $0.count >= 4 } || !common.isEmpty
        }

        private static func closest(to y: CGFloat, in rows: [CGRect]) -> Int {
            func distance(_ i: Int) -> CGFloat { max(rows[i].minY - y, y - rows[i].maxY, 0) }
            return rows.indices.min { distance($0) < distance($1) } ?? 0
        }

        func bounds(at label: CGRect, crop: CGRect) -> CGRect? {
            let center = Self.closest(to: label.midY, in: rows)
            // For consecutive displays without prose between them, use the
            // widest white gap between the numbers as the shared boundary.
            func edge(_ step: Int) -> Int {
                var current = center
                var widest: CGFloat = -1
                var split = center
                while rows.indices.contains(current + step) {
                    let next = current + step
                    let distance = max(rows[next].minY - rows[current].maxY, rows[current].minY - rows[next].maxY)
                    if distance > 18 || prose.contains(next) { break }
                    if distance > widest { widest = distance; split = current }
                    if tags.contains(next) { return split }
                    if rows[next].union(rows[center]).height > crop.height * 0.28 { break }
                    current = next
                }
                return current
            }
            let low = edge(-1), high = edge(1)
            let box = rows[low...high].reduce(CGRect.null) { $0.union($1) }
            guard box.width > 28, box.height < crop.height * 0.29, box.intersects(label) else { return nil }
            let below = low == 0 ? crop.minY : (rows[low - 1].maxY + box.minY) / 2
            let above = high == rows.count - 1 ? crop.maxY : (rows[high + 1].minY + box.maxY) / 2
            let bottom = max(below, box.minY - 7), top = min(above, box.maxY + 7)
            return CGRect(x: box.minX - 9, y: bottom, width: box.width + 18, height: top - bottom).intersection(crop)
        }
    }

    private static func endMarker(in text: String) -> NSTextCheckingResult? {
        let value = text as NSString
        return markerExpression.matches(in: text, range: NSRange(location: 0, length: value.length)).last {
            let before = value.substring(to: $0.range.location)
            // A superscript such as F(1c) belongs to the formula itself.
            guard before.last?.isLetter != true else { return false }
            return value.substring(from: NSMaxRange($0.range)).trimmingCharacters(in: .whitespacesAndNewlines)
                .allSatisfy { ".,;:，；：。".contains($0) }
        }
    }

    private static func makeLines(page: PDFPage, range: NSRange) -> [Line] {
        guard let selection = page.selection(for: range) else { return [] }
        var lines: [Line] = []
        var detached: [Line] = []
        for fragment in selection.selectionsByLine() {
            let rect = fragment.bounds(for: page).standardized
            guard let text = fragment.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !rect.isEmpty, rect.origin.x.isFinite, rect.origin.y.isFinite else { continue }
            let line = Line(text: text, bounds: rect)
            if let match = endMarker(in: text), match.range.location == 0 {
                detached.append(line)
            } else {
                lines.append(line)
            }
        }
        // PDFKit sometimes reads the right margin as a separate column. Place
        // those numbers next to the last fragment on the same physical row.
        for tag in detached {
            guard let index = lines.lastIndex(where: {
                $0.bounds.maxX <= tag.bounds.minX + 6 && $0.bounds.midY > tag.bounds.minY - 5 &&
                $0.bounds.minY < tag.bounds.maxY + 12 && $0.bounds.maxY >= tag.bounds.minY - 4 &&
                isMathLike($0.text) && endMarker(in: $0.text) == nil
            }) else { continue }
            lines.insert(tag, at: index + 1)
        }
        return lines
    }

    private static func containsProseWord(_ value: String) -> Bool {
        let words = value.lowercased().split { !$0.isLetter }
        return words.contains { proseWords.contains(String($0)) }
    }

    private static func isMathLike(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return false }
        if text.hasPrefix("and "), text.count <= 16, text.contains("=") { return true }
        guard !containsProseWord(text) else { return false }
        let letters = text.filter(\.isLetter).count
        let symbols = text.filter { !$0.isLetter && !$0.isWhitespace }.count
        let lowerWords = text.split { !$0.isLetter }.filter { $0.count >= 3 }
        if lowerWords.count >= 2 && !text.contains("=") { return false }
        return symbols > 0 || letters <= 4 || text.count <= 14
    }
}
