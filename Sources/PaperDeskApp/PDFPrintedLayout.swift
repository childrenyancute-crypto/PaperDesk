import PDFKit

/// Shared measurements of PDF page content in unrotated page coordinates.
enum PDFPrintedLayout {
    // Do not measure a neighbouring column's prose as part of the formula.
    // Require several aligned lines on each side of a genuine central gutter.
    static func textColumns(_ lines: [CGRect], crop: CGRect) -> [CGRect] {
        let longLines = lines.filter { $0.width > crop.width * 0.22 }
        let left = longLines.filter { $0.maxX < crop.midX - 3 }
        let right = longLines.filter { $0.minX > crop.midX + 3 }
        guard left.count >= 3, right.count >= 3,
              longLines.count - left.count - right.count <= 2 else { return [crop] }
        let halves = crop.divided(atDistance: crop.width / 2, from: .minXEdge)
        return [halves.slice, halves.remainder]
    }

    static func inkBands(page: PDFPage, crop: CGRect, column: CGRect) -> [CGRect]? {
        guard page.rotation == 0, crop.width > 0, crop.height > 0 else { return nil }
        let scale = min(1.75, 1800 / max(crop.width, crop.height))
        let width = Int(ceil(column.width * scale)), height = Int(ceil(crop.height * scale))
        guard width > 0, height > 0, let bitmap = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue), let pixels = bitmap.data else { return nil }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.translateBy(x: crop.minX - column.minX, y: 0)
        page.draw(with: .cropBox, to: bitmap)
        var bands = [CGRect]()
        for y in 0..<height {
            let row = pixels.advanced(by: (height - 1 - y) * bitmap.bytesPerRow)
                .assumingMemoryBound(to: UInt8.self)
            var first = 0
            while first < width && row[first] > 225 { first += 1 }
            guard first < width else { continue }
            var last = width - 1
            while last > first && row[last] > 225 { last -= 1 }
            let strip = CGRect(x: column.minX + CGFloat(first) / scale,
                               y: crop.minY + CGFloat(y) / scale,
                               width: CGFloat(last - first + 1) / scale, height: 1 / scale)
            if let previous = bands.last, strip.minY - previous.maxY < 0.45 {
                bands[bands.count - 1] = previous.union(strip)
            } else {
                bands.append(strip)
            }
        }
        guard !bands.isEmpty else { return nil }
        return bands
    }
}
