import AppKit
import SwiftUI

/// Keep the narrow divider's drag on the AppKit event path even when the
/// native PDF and selectable conversation views sit on either side.
struct ReaderInspectorDivider: NSViewRepresentable {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void

    func makeNSView(context: Context) -> DividerView {
        let view = DividerView()
        view.onDrag = onDrag
        view.onEnd = onEnd
        return view
    }

    func updateNSView(_ view: DividerView, context: Context) {
        view.onDrag = onDrag
        view.onEnd = onEnd
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DividerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    final class DividerView: NSView {
        var onDrag: ((CGFloat) -> Void)?
        var onEnd: (() -> Void)?
        private var dragStartX: CGFloat?

        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func mouseDown(with event: NSEvent) {
            dragStartX = event.locationInWindow.x
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragStartX else { return }
            onDrag?(event.locationInWindow.x - dragStartX)
        }

        override func mouseUp(with event: NSEvent) {
            guard dragStartX != nil else { return }
            dragStartX = nil
            onEnd?()
        }
    }
}
