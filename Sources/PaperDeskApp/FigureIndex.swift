import PDFKit

/// A caption is a candidate, not proof of a figure. Require a separate
/// graphic above it and reject duplicate destinations within the document.
enum FigureIndex {
    private static let caption = try! NSRegularExpression(
        pattern: #"^\h*(?:Fig(?:ure)?\.?|图|圖)\h*[(（]?((?:[A-Za-z]\.)?\d+(?:\.\d+)*[a-z]?)[)）]?(?=[.:：．。\s]|$|\p{Han})"#,
        options: [.caseInsensitive])
    private static let possibleCaption = try! NSRegularExpression(
        pattern: #"(?:fig(?:ure)?\.?|图|圖)\h*[(（]?(?:[a-z]\.)?\d"#, options: [.caseInsensitive])

    private struct Line {
        let bounds: CGRect
        let text: String
        var label: String? {
            let value = text as NSString
            guard let match = caption.firstMatch(in: text, range: NSRange(location: 0, length: value.length))
            else { return nil }
            return value.substring(with: match.range(at: 1))
        }

        var isParagraph: Bool {
            let words = text.split { !$0.isLetter }.filter { $0.count >= 3 }
            return words.count >= 4 || text.unicodeScalars.filter { $0.properties.isIdeographic }.count >= 9
        }
    }

    static func build(document: PDFDocument) -> [String: EquationTarget] {
        var candidates: [String: [EquationTarget]] = [:]
        for pageIndex in 0..<document.pageCount {
            if Task.isCancelled { return [:] }
            autoreleasepool {
                guard let page = document.page(at: pageIndex), let text = page.string else { return }
                let full = NSRange(location: 0, length: text.utf16.count)
                guard possibleCaption.firstMatch(in: text, range: full) != nil,
                      let selection = page.selection(for: full) else { return }
                let lines = selection.selectionsByLine().compactMap { part -> Line? in
                    guard let text = part.string, !text.isEmpty else { return nil }
                    let rect = part.bounds(for: page).standardized
                    guard !rect.isEmpty, rect.minX.isFinite, rect.minY.isFinite else { return nil }
                    return Line(bounds: rect, text: text)
                }
                let crop = page.bounds(for: .cropBox)
                let columns = PDFPrintedLayout.textColumns(lines.map(\.bounds), crop: crop)
                for column in columns {
                    let local = lines.filter { column.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) }
                    let captions = local.filter { $0.label != nil }
                    guard !captions.isEmpty,
                          let bands = PDFPrintedLayout.inkBands(page: page, crop: crop, column: column) else { continue }
                    let paragraphs = local.filter { $0.isParagraph || $0.label != nil }
                    for line in captions {
                        guard let label = line.label,
                              let box = figure(above: line, bands: bands, paragraphs: paragraphs, column: column)
                        else { continue }
                        candidates[label, default: []].append(EquationTarget(pageIndex: pageIndex, bounds: box))
                    }
                }
            }
        }
        return candidates.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    private static func figure(above caption: Line, bands: [CGRect], paragraphs: [Line], column: CGRect) -> CGRect? {
        // Bands are ordered from bottom to top in PDF coordinates. Locate
        // the actual printed caption, then walk up across connected panels.
        let height = min(18, max(8, caption.bounds.height))
        guard let base = bands.firstIndex(where: {
            $0.insetBy(dx: 0, dy: -1).contains(CGPoint(x: caption.bounds.midX, y: caption.bounds.midY))
        }), base + 1 < bands.count, bands[base].height < height * 2 else { return nil }
        let gap = bands[base + 1].minY - bands[base].maxY
        guard gap >= 2, gap <= max(48, height * 3.5) else { return nil }
        var drawing = CGRect.null
        var top = base
        var tallest: CGFloat = 0
        for i in (base + 1)..<bands.count {
            let band = bands[i]
            if i > base + 1, band.minY - bands[i - 1].maxY > height * 1.65 { break }
            if band.height < height * 2, paragraphs.contains(where: {
                band.minY <= $0.bounds.midY && band.maxY >= $0.bounds.midY
            }) { break }
            drawing = drawing.union(band)
            tallest = max(tallest, band.height)
            top = i
        }
        guard !drawing.isNull, drawing.height >= height * 2.4, drawing.width >= 42,
              drawing.height < column.height * 0.8,
              tallest > height * 2 || (top - base >= 4 && drawing.height >= height * 5) else { return nil }
        // Include tightly spaced caption continuations, but keep the next
        // paragraph or section heading outside the preview.
        var bottom = base
        while bottom > 0, base - bottom < 6 {
            let next = bands[bottom - 1]
            guard next.height <= height * 1.55, bands[bottom].minY - next.maxY < height * 0.6,
                  abs(next.minX - bands[base].minX) < height * 2 || abs(next.midX - bands[base].midX) < height * 2
            else { break }
            bottom -= 1
        }
        let ink = bands[bottom...base].reduce(drawing) { $0.union($1) }
        let lower = bottom > 0 ? (bands[bottom - 1].maxY + ink.minY) / 2 : column.minY
        let upper = top + 1 < bands.count ? (bands[top + 1].minY + ink.maxY) / 2 : column.maxY
        let region = CGRect(x: column.minX, y: lower, width: column.width, height: upper - lower)
        return ink.insetBy(dx: -10, dy: -8).intersection(region)
    }
}
