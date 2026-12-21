import AppKit
import SwiftUI

/// Tracks which pane the reader last clicked, including clicks on native PDF
/// and selectable reply views that can handle mouse events themselves.
struct ReaderZoomKeyboard: NSViewRepresentable {
    enum Target: Equatable { case discussion, pdf }

    let target: Target
    let activate: (Target) -> Void
    let changeZoom: (Target, Int) -> Bool

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.target = target
        view.activate = activate
        view.changeZoom = changeZoom
        view.installMonitor()
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.target = target
        view.activate = activate
        view.changeZoom = changeZoom
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: KeyView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.removeMonitor() }

    final class KeyView: NSView {
        var target: Target = .pdf
        var activate: ((Target) -> Void)?
        var changeZoom: ((Target, Int) -> Bool)?
        private var monitor: Any?

        func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let window = event.window, window === self.window,
                      window.attachedSheet == nil else { return event }
                if event.type != .keyDown {
                    MainActor.assumeIsolated {
                        let point = self.convert(event.locationInWindow, from: nil)
                        if self.bounds.intersection(self.visibleRect).contains(point) { self.activate?(self.target) }
                    }
                    return event
                }
                guard let step = Self.zoomStep(for: event) else { return event }
                let handled = MainActor.assumeIsolated { self.changeZoom?(self.target, step) == true }
                return handled ? nil : event
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        private static func zoomStep(for event: NSEvent) -> Int? {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let allowed: NSEvent.ModifierFlags = [.command, .shift, .capsLock, .numericPad]
            guard modifiers.contains(.command), modifiers.subtracting(allowed).isEmpty else { return nil }
            switch event.charactersIgnoringModifiers {
            case "+", "=": return 1
            case "-": return -1
            case "0": return 0
            default: return nil
            }
        }
    }
}
