import CoreGraphics
import PDFKit
import PaperDeskCore

/// Keeps source marks useful as reading cues by rejecting citation regions
/// that cover a substantial part of a PDF page. Explicit reader selections
/// are handled separately and remain valid even when they are large.
enum CitationFootprint {
    /// Include every line of a quote, so splitting a block into line
    /// rectangles cannot turn a page-length excerpt into a small mark.
    static func isOversized(_ regions: [PageRegion], on page: PDFPage) -> Bool {
        let crop = page.bounds(for: .cropBox).standardized
        guard crop.width > 0, crop.height > 0 else { return false }

        var bounds = CGRect.null
        for region in regions {
            guard region.width.isFinite, region.height.isFinite,
                  region.x.isFinite, region.y.isFinite,
                  region.width > 0, region.height > 0 else { continue }
            let rect = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
            bounds = bounds.union(rect.intersection(crop))
        }
        guard !bounds.isEmpty else { return false }
        let widthRatio = bounds.width / crop.width
        let heightRatio = bounds.height / crop.height
        return (heightRatio >= 0.20 && widthRatio >= 0.60) || heightRatio >= 0.34
    }
}
