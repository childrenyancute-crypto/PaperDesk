//
//  MathImage.swift
//  
//
//  Created by Peter Tang on 15/9/2023.
//

import Foundation

#if os(iOS) || os(visionOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

public struct MathImage {
    public var font: MathFont = .latinModernFont
    public var fontSize: CGFloat
    public var textColor: MTColor

    public var labelMode: MTMathUILabelMode
    public var textAlignment: MTTextAlignment

    public var contentInsets: MTEdgeInsets = MTEdgeInsetsZero
    
    public let latex: String
    
    private(set) var intrinsicContentSize = CGSize.zero

    public init(latex: String, fontSize: CGFloat, textColor: MTColor, labelMode: MTMathUILabelMode = .display, textAlignment: MTTextAlignment = .center) {
        self.latex = latex
        self.fontSize = fontSize
        self.textColor = textColor
        self.labelMode = labelMode
        self.textAlignment = textAlignment
    }
}
extension MathImage {
    public var currentStyle: MTLineStyle {
        switch labelMode {
            case .display: return .display
            case .text: return .text
        }
    }
    private func intrinsicContentSize(_ displayList: MTMathListDisplay) -> CGSize {
        CGSize(width: displayList.width + contentInsets.left + contentInsets.right,
               height: displayList.ascent + displayList.descent + contentInsets.top + contentInsets.bottom)
    }
    public struct LayoutInfo {
        public var ascent: CGFloat = 0
        public var descent: CGFloat = 0

        public init(ascent: CGFloat, descent: CGFloat) {
            self.ascent = ascent
            self.descent = descent
        }
    }
    public mutating func asImage(scale: CGFloat = 0) -> (NSError?, MTImage?, LayoutInfo?) {
        func layoutImage(size: CGSize, displayList: MTMathListDisplay) {
            var textX = CGFloat(0)
            switch self.textAlignment {
                case .left:   textX = contentInsets.left
                case .center: textX = (size.width - contentInsets.left - contentInsets.right - displayList.width) / 2 + contentInsets.left
                case .right:  textX = size.width - displayList.width - contentInsets.right
            }
            let availableHeight = size.height - contentInsets.bottom - contentInsets.top
            
            // center things vertically
            var height = displayList.ascent + displayList.descent
            if height < fontSize/2 {
                height = fontSize/2  // set height to half the font size
            }
            let textY = (availableHeight - height) / 2 + displayList.descent + contentInsets.bottom
            displayList.position = CGPoint(x: textX, y: textY)
        }
        guard fontSize.isFinite, fontSize > 0, scale.isFinite, scale >= 0 else {
            return (nil, nil, nil)
        }
        var error: NSError?
        let mtfont: MTFont? = font.mtfont(size: fontSize)

        guard let mathList = MTMathListBuilder.build(fromString: latex, error: &error), error == nil,
              let displayList = MTTypesetter.createLineForMathList(mathList, font: mtfont, style: currentStyle) else {
            return (error, nil, nil)
        }

        intrinsicContentSize = intrinsicContentSize(displayList)
        displayList.textColor = textColor

        let size = intrinsicContentSize.regularized
        // Check dimensions before converting them to Int or allocating a bitmap.
        // Budget for a Retina display even when NSImage draws lazily.
        let pixelScale = scale > 0 ? scale : 2
        let width = ceil(size.width * pixelScale)
        let height = ceil(size.height * pixelScale)
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              width * height <= 4_194_304, displayList.descent.isFinite else {
            return (nil, nil, nil)
        }
        layoutImage(size: size, displayList: displayList)
        
        #if os(iOS) || os(visionOS)
            let format = UIGraphicsImageRendererFormat.default()
            if scale > 0 { format.scale = scale }
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let image = renderer.image { rendererContext in
                rendererContext.cgContext.saveGState()
                rendererContext.cgContext.concatenate(.flippedVertically(size.height))
                displayList.draw(rendererContext.cgContext)
                rendererContext.cgContext.restoreGState()
            }
            return (nil, image, LayoutInfo(ascent: displayList.ascent, descent: displayList.descent))
        #endif
        #if os(macOS)
            if scale > 0 {
                let pixelsWide = Int(width)
                let pixelsHigh = Int(height)
                guard let representation = NSBitmapImageRep(bitmapDataPlanes: nil,
                                                           pixelsWide: pixelsWide,
                                                           pixelsHigh: pixelsHigh,
                                                           bitsPerSample: 8,
                                                           samplesPerPixel: 4,
                                                           hasAlpha: true,
                                                           isPlanar: false,
                                                           colorSpaceName: .deviceRGB,
                                                           bytesPerRow: 0,
                                                           bitsPerPixel: 0) else {
                    return (nil, nil, nil)
                }
                representation.size = size
                guard let graphics = NSGraphicsContext(bitmapImageRep: representation) else {
                    return (nil, nil, nil)
                }
                graphics.cgContext.saveGState()
                displayList.draw(graphics.cgContext)
                graphics.cgContext.restoreGState()
                let image = NSImage(size: size)
                image.addRepresentation(representation)
                return (nil, image, LayoutInfo(ascent: displayList.ascent, descent: displayList.descent))
            }
            let image = NSImage(size: size, flipped: false) { bounds in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                context.saveGState()
                displayList.draw(context)
                context.restoreGState()
                return true
            }
            return (nil, image, LayoutInfo(ascent: displayList.ascent, descent: displayList.descent))
        #endif
    }
}
private extension CGAffineTransform {
    static func flippedVertically(_ height: CGFloat) -> CGAffineTransform {
        var transform = CGAffineTransform(scaleX: 1, y: -1)
        transform = transform.translatedBy(x: 0, y: -height)
        return transform
    }
}
extension CGSize {
    fileprivate var regularized: CGSize {
        CGSize(width: ceil(width), height: ceil(height))
    }
}
