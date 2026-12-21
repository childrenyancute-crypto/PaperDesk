import AppKit
import PDFKit
import PaperDeskCore

/// A page-space anchor survives a change in window size or sidebar width.
struct EquationBookmark {
    let pageIndex: Int
    let point: CGPoint
    let zoom: PDFZoomMode
}

@MainActor
final class EquationSession {
    weak var view: PDFView?
    var scroll: (serial: Int, point: CGPoint)?
    var indexing: Task<[String: EquationTarget], Never>?
    let previews = NSCache<NSString, NSImage>()

    init() {
        previews.countLimit = 16
        previews.totalCostLimit = 16 * 1024 * 1024
    }

    deinit { indexing?.cancel() }

    func bookmark(document: PDFDocument, zoom: PDFZoomMode) -> EquationBookmark? {
        guard let view, view.document === document,
              let clip = view.documentView?.enclosingScrollView?.contentView else { return nil }
        let center = view.convert(CGPoint(x: clip.bounds.midX, y: clip.bounds.midY), from: clip)
        guard let page = view.page(for: center, nearest: true) else { return nil }
        return EquationBookmark(pageIndex: document.index(for: page),
                                point: view.convert(center, to: page), zoom: zoom)
    }
}

extension AppModel {
    var canReturnFromEquation: Bool { !equationHistory.isEmpty }

    func resetEquationNavigation() {
        equationSession.indexing?.cancel()
        equationSession.indexing = nil
        equationSession.previews.removeAllObjects()
        equationSession.scroll = nil
        equationLinks = nil
        equationHistory.removeAll()
    }

    /// Read the original PDF locally, once per open paper. PDFKit's document
    /// used by the reader stays on the main thread throughout the scan.
    func prepareEquationLinks() {
        guard let paper = selectedPaper, equationLinks == nil, equationSession.indexing == nil else { return }
        let url = store.pdfURL(for: paper)
        let worker = Task.detached(priority: .utility) { () -> [String: EquationTarget] in
            guard !Task.isCancelled, let pdf = PDFDocument(url: url) else { return [:] }
            var targets = EquationIndex.build(document: pdf)
            for (label, target) in FigureIndex.build(document: pdf) {
                targets[EquationLinks.figureKey(label)] = target
            }
            return targets
        }
        equationSession.indexing = worker
        Task { [weak self] in
            let targets = await worker.value
            guard let self, !worker.isCancelled, self.selectedPaper?.id == paper.id,
                  self.selectedPaper?.fileHash == paper.fileHash else { return }
            self.equationSession.indexing = nil
            self.equationLinks = EquationLinks(labels: Set(targets.keys), open: { [weak self] number in
                guard let self, self.selectedPaper?.id == paper.id, self.selectedPaper?.fileHash == paper.fileHash,
                      let target = targets[number] else { return }
                self.openEquation(target)
            }, preview: { [weak self] number in
                guard let self, self.selectedPaper?.id == paper.id, self.selectedPaper?.fileHash == paper.fileHash,
                      let target = targets[number] else { return nil }
                return self.previewEquation(number, at: target)
            })
        }
    }

    private func previewEquation(_ number: String, at target: EquationTarget) -> NSImage? {
        if let cached = equationSession.previews.object(forKey: number as NSString) { return cached }
        guard let page = document?.page(at: target.pageIndex),
              let data = try? PDFRegionRenderer.render(page: page, bounds: target.bounds, scaleLimit: 4),
              let image = NSImage(data: data) else { return nil }
        let cost = Int(image.size.width * image.size.height * 4)
        // The bitmap supplies Retina detail; layout uses PDF points, not pixels.
        image.size = target.bounds.applying(page.transform(for: .cropBox)).standardized.size
        equationSession.previews.setObject(image, forKey: number as NSString, cost: cost)
        return image
    }

    private func openEquation(_ target: EquationTarget) {
        guard let document, document.page(at: target.pageIndex) != nil else { return }
        let origin = equationSession.bookmark(document: document, zoom: zoomMode)
        let rect = target.bounds
        let region = PageRegion(pageIndex: target.pageIndex, x: rect.minX, y: rect.minY,
                                width: rect.width, height: rect.height)
        let serial = navigationSerial
        navigate(pageIndex: target.pageIndex, regions: [region])
        guard navigationSerial != serial else { return }
        clearCitationMarks()
        if let origin {
            if equationHistory.count >= 64 { equationHistory.removeFirst() }
            equationHistory.append(origin)
        }
        equationSession.scroll = (navigationSerial, CGPoint(x: rect.midX, y: rect.midY))
    }

    func returnFromEquation() {
        guard let position = equationHistory.last, document?.page(at: position.pageIndex) != nil else { return }
        let serial = navigationSerial
        navigate(pageIndex: position.pageIndex)
        guard navigationSerial != serial else { return }
        clearCitationMarks()
        zoomMode = position.zoom
        equationSession.scroll = (navigationSerial, position.point)
        equationHistory.removeLast()
    }
}

extension PDFReaderContainer {
    func centerEquationPosition(_ point: CGPoint, on page: PDFPage) {
        // Tell PDFKit which page is active before refining the exact scroll offset.
        if pdfView.currentPage !== page { pdfView.go(to: page) }
        guard let content = pdfView.documentView, let scroll = content.enclosingScrollView else {
            pdfView.go(to: PDFDestination(page: page, at: point))
            return
        }
        let clip = scroll.contentView
        let target = content.convert(pdfView.convert(point, from: page), from: pdfView)
        var bounds = clip.bounds
        bounds.origin = CGPoint(x: target.x - bounds.width / 2, y: target.y - bounds.height / 2)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
        overlay.needsDisplay = true
    }
}
