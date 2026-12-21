import AppKit
import CoreText
import Foundation
import PDFKit
import SwiftUI
import PaperDeskCore
import PaperDeskStorage

private struct EquationCheckText {
    let text: String
    let origin: CGPoint
    let size: CGFloat
    let bold: Bool
}

private func drawEquationCheckText(_ item: EquationCheckText, in context: CGContext) {
    let fontName = item.bold ? "Times-Bold" : "Times-Roman"
    let font = CTFontCreateWithName(fontName as CFString, item.size, nil)
    let attributes = [kCTFontAttributeName: font] as CFDictionary
    guard let attributed = CFAttributedStringCreate(nil, item.text as CFString, attributes) else { return }
    context.textPosition = item.origin
    CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
}

private func writeEquationCheckPDF(at url: URL, plain: Bool = false) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
        throw PaperDeskError.invalid("无法创建公式跳转自检 PDF。")
    }

    let pages: [[EquationCheckText]]
    if plain {
        pages = [[
            EquationCheckText(text: "A second paper", origin: CGPoint(x: 48, y: 730), size: 21, bold: true),
            EquationCheckText(text: "This page intentionally contains no numbered equations.", origin: CGPoint(x: 48, y: 690), size: 13, bold: false)
        ]]
    } else {
        pages = [
            [
                EquationCheckText(text: "Equation navigation fixture", origin: CGPoint(x: 48, y: 730), size: 21, bold: true),
                EquationCheckText(text: "The prose refers to equation (3.2), but this is only a body mention.", origin: CGPoint(x: 48, y: 680), size: 13, bold: false),
                EquationCheckText(text: "p + q = r", origin: CGPoint(x: 64, y: 600), size: 17, bold: false),
                EquationCheckText(text: "(2.4)", origin: CGPoint(x: 526, y: 600), size: 14, bold: false),
                EquationCheckText(text: "The next paragraph cites Eq. (2.4).", origin: CGPoint(x: 48, y: 530), size: 13, bold: false)
            ],
            [
                EquationCheckText(text: "Appendix A", origin: CGPoint(x: 48, y: 730), size: 21, bold: true),
                EquationCheckText(text: "z = alpha + beta", origin: CGPoint(x: 64, y: 600), size: 17, bold: false),
                EquationCheckText(text: "(A.3)", origin: CGPoint(x: 526, y: 600), size: 14, bold: false),
                EquationCheckText(text: "u + v = w", origin: CGPoint(x: 64, y: 500), size: 17, bold: false),
                EquationCheckText(text: "(3.2)", origin: CGPoint(x: 526, y: 500), size: 14, bold: false)
            ],
            [
                EquationCheckText(text: "Duplicate equation labels", origin: CGPoint(x: 48, y: 730), size: 21, bold: true),
                EquationCheckText(text: "m + n = k", origin: CGPoint(x: 64, y: 600), size: 17, bold: false),
                EquationCheckText(text: "(3.2)", origin: CGPoint(x: 526, y: 600), size: 14, bold: false),
                EquationCheckText(text: "The duplicate label must not become a guessed destination.", origin: CGPoint(x: 48, y: 520), size: 13, bold: false)
            ]
        ]
    }

    for (index, page) in pages.enumerated() {
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(mediaBox)
        context.setFillColor(CGColor(gray: 0.1, alpha: 1))
        for item in page { drawEquationCheckText(item, in: context) }
        if !plain {
            context.setStrokeColor(CGColor(gray: 0.1, alpha: 1))
            context.setLineWidth(2)
            context.strokeEllipse(in: CGRect(x: 180, y: 300, width: 220, height: 100))
            let label = index == 2 ? "1" : "2"
            drawEquationCheckText(EquationCheckText(text: "Figure \(label). A vector illustration.",
                                    origin: CGPoint(x: 180, y: 270), size: 13, bold: true), in: context)
            drawEquationCheckText(EquationCheckText(text: "Figure 3 is only mentioned in this paragraph.",
                                    origin: CGPoint(x: 48, y: 218), size: 13, bold: false), in: context)
        }
        context.endPDFPage()
    }
    context.closePDF()
}

private func equationPointDistance(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
    hypot(lhs.x - rhs.x, lhs.y - rhs.y)
}

private func writeEquationBoundsFixture(at url: URL) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
        throw PaperDeskError.invalid("无法创建公式范围自检 PDF。")
    }
    context.beginPDFPage(nil)
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(mediaBox)
    context.setFillColor(CGColor(gray: 0.1, alpha: 1))

    // The first target is a two-line display equation. The label is placed in
    // a separate right-hand text run, which is how PDFKit exposes many real
    // journal PDFs. The expected bounds must contain both formula lines and
    // the complete label.
    let items = [
        EquationCheckText(text: "Context before the first display.", origin: CGPoint(x: 48, y: 718), size: 13, bold: false),
        EquationCheckText(text: "alpha = beta + gamma", origin: CGPoint(x: 74, y: 642), size: 22, bold: false),
        EquationCheckText(text: "delta = epsilon / zeta", origin: CGPoint(x: 104, y: 610), size: 22, bold: false),
        EquationCheckText(text: "(9.1)", origin: CGPoint(x: 526, y: 610), size: 16, bold: false),
        EquationCheckText(text: "Context after the first display.", origin: CGPoint(x: 48, y: 558), size: 13, bold: false),

        // This is a long single-line expression with a detached number. It
        // catches the common case where the left edge of a formula or its
        // right-hand label is clipped by a too-tight union rectangle.
        EquationCheckText(text: "x = (a + b) / (c + d) + sqrt(q)", origin: CGPoint(x: 56, y: 456), size: 20, bold: false),
        EquationCheckText(text: "(9.2)", origin: CGPoint(x: 526, y: 456), size: 16, bold: false),
        EquationCheckText(text: "A nearby sentence must stay outside the captured region.", origin: CGPoint(x: 48, y: 408), size: 13, bold: false),

        // A stacked fraction-like construction. Each part is a separate text
        // run so the bounds test covers the numerator, rule and denominator.
        EquationCheckText(text: "N", origin: CGPoint(x: 256, y: 326), size: 19, bold: false),
        EquationCheckText(text: "--------", origin: CGPoint(x: 244, y: 306), size: 13, bold: false),
        EquationCheckText(text: "D", origin: CGPoint(x: 257, y: 280), size: 19, bold: false),
        EquationCheckText(text: "(9.3)", origin: CGPoint(x: 526, y: 306), size: 16, bold: false),
        EquationCheckText(text: "The line below is ordinary prose and must not be included.", origin: CGPoint(x: 48, y: 226), size: 13, bold: false)
    ]
    for item in items { drawEquationCheckText(item, in: context) }
    // A drawn fraction rule has no characters in PDFKit's text extraction.
    context.fill(CGRect(x: 214, y: 308, width: 92, height: 1))
    context.endPDFPage()
    context.closePDF()
}

private func equationFixtureBounds(_ text: String, on page: PDFPage) throws -> CGRect {
    guard let value = page.string as NSString? else {
        throw PaperDeskError.invalid("公式范围自检页面没有文字。")
    }
    let range = value.range(of: text)
    guard range.location != NSNotFound, let selection = page.selection(for: range) else {
        throw PaperDeskError.invalid("公式范围自检找不到文字：\(text)")
    }
    let bounds = selection.bounds(for: page).standardized
    guard bounds.width > 0, bounds.height > 0 else {
        throw PaperDeskError.invalid("公式范围自检得到空范围：\(text)")
    }
    return bounds
}

private func equationBoundsContain(_ outer: CGRect, _ inner: CGRect, padding: CGFloat = 1) -> Bool {
    outer.minX <= inner.minX + padding && outer.minY <= inner.minY + padding &&
        outer.maxX >= inner.maxX - padding && outer.maxY >= inner.maxY - padding
}

@MainActor
extension ReaderSelfCheck {
    /// Exercises the complete equation path against a real PDFKit view.  The
    /// fixture deliberately puts equation numbers on the far right, repeats
    /// one number on two pages, and mentions that number in ordinary prose.
    static func checkEquations() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperdesk-equation-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        try checkEquationBounds(in: directory)

        let source = directory.appendingPathComponent("Equation navigation fixture.pdf")
        try writeEquationCheckPDF(at: source)
        let suite = "paperdesk.equation-check." + directory.lastPathComponent
        guard let preferences = UserDefaults(suiteName: suite) else {
            throw PaperDeskError.invalid("无法打开公式跳转自检设置。")
        }
        defer { preferences.removePersistentDomain(forName: suite) }

        let model = try AppModel(store: LibraryStore(rootURL: directory.appendingPathComponent("library")),
                                 preferences: preferences)
        model.openPDF(url: source)
        model.cancelProjectNamePrompt()
        guard let document = model.document, document.pageCount == 3,
              let firstPage = document.page(at: 0) else {
            throw PaperDeskError.invalid("公式跳转自检没有打开三页测试 PDF。")
        }

        _ = NSApplication.shared
        try checkNoteRendering(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: ReaderView(model: model).defaultAppStorage(preferences))
        window.contentView = hosting
        window.orderBack(nil)

        func settle(_ duration: TimeInterval = 0.2) {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(duration))
            hosting.layoutSubtreeIfNeeded()
        }
        func findReader(in view: NSView) -> PDFReaderContainer? {
            if let reader = view as? PDFReaderContainer { return reader }
            for child in view.subviews {
                if let reader = findReader(in: child) { return reader }
            }
            return nil
        }

        settle()
        guard let reader = findReader(in: hosting) else {
            throw PaperDeskError.invalid("无法定位公式跳转自检的实际 PDF 阅读视图。")
        }
        reader.setZoomMode(.fitWidth)
        reader.pdfView.go(to: firstPage)
        settle()
        guard let scrollView = reader.pdfView.documentView?.enclosingScrollView else {
            throw PaperDeskError.invalid("公式跳转自检无法取得 PDF 滚动区域。")
        }

        let clip = scrollView.contentView
        // Establish a non-default reading position before recording the first
        // equation jump. This is the position the two returns must restore.
        var moved = clip.bounds
        moved.origin.y += 120
        clip.scroll(to: clip.constrainBoundsRect(moved).origin)
        scrollView.reflectScrolledClipView(clip)
        settle()
        let initialOrigin = clip.bounds.origin
        let initialPageIndex = document.index(for: reader.pdfView.currentPage ?? firstPage)

        guard let selection = document.findString("The prose refers to equation", withOptions: []).first else {
            throw PaperDeskError.invalid("公式跳转自检无法创建独立的阅读选区。")
        }
        model.captureSelection(selection, document: document)
        let selectionsBefore = model.activeSelections
        guard !selectionsBefore.isEmpty, model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("公式跳转自检的选区或出处标注初始状态不正确。")
        }

        model.prepareEquationLinks()
        let indexDeadline = Date().addingTimeInterval(5)
        while model.equationLinks?.labels.isEmpty != false, Date() < indexDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()
        }
        guard let links = model.equationLinks else {
            throw PaperDeskError.invalid("公式编号索引未在限定时间内完成。")
        }
        guard links.labels.contains("2.4"), links.labels.contains("A.3"),
              !links.labels.contains("3.2") else {
            throw PaperDeskError.invalid("公式索引没有可靠排除正文提及和重复编号：\(links.labels.sorted())")
        }

        let figure = EquationLinks.figureKey("1")
        guard links.figureLabels == ["1"], let illustration = links.preview(figure),
              illustration.size.width >= 220, illustration.size.height >= 130,
              illustration.size.height < 190 else {
            throw PaperDeskError.invalid("Illustration, caption or duplicate filtering failed: \(links.figureLabels)")
        }
        let beforePreview = clip.bounds.origin
        guard let preview = links.preview("2.4"), preview.size.width > 0, preview.size.height > 0 else {
            throw PaperDeskError.invalid("公式悬停预览没有生成有效图像。")
        }
        settle(0.05)
        guard equationPointDistance(beforePreview, clip.bounds.origin) <= 3,
              document.index(for: reader.pdfView.currentPage ?? firstPage) == initialPageIndex,
              model.activeSelections == selectionsBefore,
              model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("公式预览意外移动阅读位置，或污染了出处标注/阅读选区。")
        }

        links.open("2.4")
        settle()
        guard model.canReturnFromEquation, model.equationHistory.count == 1,
              document.index(for: reader.pdfView.currentPage ?? firstPage) == 0,
              model.activeSelections == selectionsBefore, model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("公式 (2.4) 没有可靠跳转，或改变了出处标注/阅读选区。")
        }
        let firstJumpOrigin = clip.bounds.origin

        guard let appendixPage = document.page(at: 1) else {
            throw PaperDeskError.invalid("公式跳转自检缺少附录页。")
        }
        links.open("A.3")
        settle()
        guard model.canReturnFromEquation, model.equationHistory.count == 2,
              document.index(for: reader.pdfView.currentPage ?? appendixPage) == 1,
              model.activeSelections == selectionsBefore, model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("公式 (A.3) 跳转后页面、选区或标注状态不正确。")
        }

        model.zoomMode = .fixed(1.7)
        settle()
        guard abs(reader.pdfView.scaleFactor - 1.7) < 0.01 else {
            throw PaperDeskError.invalid("无法在跳转后调整缩放比例。")
        }
        model.returnFromEquation()
        settle()
        guard model.zoomMode == .fitWidth, model.canReturnFromEquation, model.equationHistory.count == 1,
              document.index(for: reader.pdfView.currentPage ?? firstPage) == 0,
              equationPointDistance(firstJumpOrigin, clip.bounds.origin) <= 3,
              model.activeSelections == selectionsBefore, model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("第一次返回没有恢复 (2.4) 跳转前的精确位置。")
        }

        model.returnFromEquation()
        settle()
        guard !model.canReturnFromEquation, model.equationHistory.isEmpty,
              document.index(for: reader.pdfView.currentPage ?? firstPage) == initialPageIndex,
              equationPointDistance(initialOrigin, clip.bounds.origin) <= 3,
              model.activeSelections == selectionsBefore, model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("第二次返回没有恢复公式跳转前的原始位置或隔离状态。")
        }

        links.open(figure)
        settle()
        guard model.canReturnFromEquation, reader.pdfView.currentPage === document.page(at: 2),
              model.activeSelections == selectionsBefore, model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("Figure jump landed off target.")
        }
        model.returnFromEquation()
        settle()
        guard equationPointDistance(initialOrigin, clip.bounds.origin) <= 3 else {
            throw PaperDeskError.invalid("Figure navigation lost the reading position.")
        }
        print("PASS: figure crop, duplicate captions, figure jump and exact return")
        links.open("A.3")
        settle()
        guard model.canReturnFromEquation else {
            throw PaperDeskError.invalid("切换论文前未建立公式返回记录。")
        }
        let secondSource = directory.appendingPathComponent("A different paper.pdf")
        try writeEquationCheckPDF(at: secondSource, plain: true)
        model.openPDF(url: secondSource)
        model.cancelProjectNamePrompt()
        settle()
        guard model.equationLinks == nil, model.equationHistory.isEmpty,
              !model.canReturnFromEquation, model.equationSession.scroll == nil,
              model.activeCitationMarks.isEmpty, model.activeSelections.isEmpty else {
            throw PaperDeskError.invalid("切换 PDF 后没有清理公式跳转、出处标注或阅读选区状态。")
        }

        print("PASS: equation labels are located on the correct pages while body mentions and duplicate labels stay unlinked")
        print("PASS: equation previews do not move the reader, and two jumps return to the exact saved positions")
        print("PASS: equation navigation stays separate from citation marks and reading selections, and resets on PDF switch")
    }

    private static func checkNoteRendering(model: AppModel) throws {
        guard let paper = model.selectedPaper else { throw PaperDeskError.invalid("测试文献未打开。") }
        let state = PaperNotesSheetState()
        let original = ReadingNote(paperID: paper.id, pageIndex: 0, pageLabel: "1", content: "Original", kind: "note")
        state.draft(for: original).wrappedValue = "Local $x$"
        var external = original
        external.content = "External"
        external.revision += 1
        state.reconcile([external])
        guard state.dirtyNoteIDs == [original.id], state.conflicts[original.id] != nil,
              state.snapshot(for: external) == original, state.draft(for: external).wrappedValue == "Local $x$" else {
            throw PaperDeskError.invalid("笔记有外部更新时丢失了本地修改或版本信息。")
        }
        state.reconcile([])
        guard state.conflicts[original.id] != nil, state.drafts[original.id] == "Local $x$",
              state.snapshots[original.id] == original else {
            throw PaperDeskError.invalid("笔记删除后未能保留本地草稿。")
        }
        state.discardAll()
        guard state.dirtyNoteIDs.isEmpty, state.conflicts.isEmpty, state.snapshots.isEmpty else {
            throw PaperDeskError.invalid("放弃修改后仍有未清理的笔记草稿。")
        }
        print("PASS: local note edits survive concurrent updates and deletion until explicitly discarded")
        let source = #"""
        ### 能量与动量
        - **能量**为 $E$，动量为 \(p\)。
        - 静质量记作 $m$。
        \[E^2 = p^2 c^2 + m^2 c^4\]
        | 情形 | 能量 |
        | --- | --- |
        | 静止 | $mc^2$ |
        | 光子 | $pc$ |

        代码 `$x$` 和不支持的 $\unknown{x}$ 应保留原文。
        """#
        let quote = #"原文中的 $E=mc^2$"#
        _ = try model.store.insertNote(ReadingNote(paperID: paper.id, pageIndex: 0, pageLabel: "1",
                                                   quote: quote, content: source, kind: "note"))
        let displays = #"$$\frac{a}{b}$$ 取极限，再用 $x^2$"# + String(repeating: "\n$$y=2$$", count: 12)
        _ = try model.store.insertNote(ReadingNote(paperID: paper.id, pageIndex: 1, pageLabel: "2",
                                                   content: displays, source: "ai", status: "draft", kind: "note"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: PaperNotesSheet(model: model))
        window.contentView = host
        window.orderBack(nil)
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            host.layoutSubtreeIfNeeded()
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        settle()
        let views = descendants(host)
        let texts = views.compactMap { $0 as? LatexTextView }
        let body = texts.filter { $0.isSelectable && $0.copySource == source }
        let rows = texts.filter { !$0.isSelectable }
        guard rows.count == 2, rows.allSatisfy({ $0.textContainer?.maximumNumberOfLines == 2 && $0.bounds.height < 80 }),
              rows.contains(where: { $0.copySource == displays && $0.string.hasPrefix("\u{FFFC}") }),
              texts.contains(where: { $0.copySource == quote && $0.string.contains("\u{FFFC}") }),
              body.contains(where: { $0.string.hasPrefix("能量与动量\n• 能量") && $0.string.contains("\u{FFFC}") }),
              body.contains(where: { $0.string == "光子" }),
              body.contains(where: { $0.string.contains(#"代码 $x$ 和不支持的 $\unknown{x}$"#) }),
              !body.contains(where: { $0.string.contains(#"\["#) || $0.string.contains("**") }) else {
            throw PaperDeskError.invalid("笔记摘要、正文、表格或公式排版不正确。")
        }
        func switchMode(to segment: Int) throws {
            guard let picker = descendants(host).compactMap({ $0 as? NSSegmentedControl })
                .first(where: { $0.segmentCount == 2 }) else {
                throw PaperDeskError.invalid("无法切换笔记预览和编辑。")
            }
            picker.selectedSegment = segment
            picker.sendAction(picker.action, to: picker.target)
            settle()
        }
        try switchMode(to: 1)
        guard let editor = descendants(host).compactMap({ $0 as? NSTextView }).first(where: { $0.isEditable }),
              editor.string == source else { throw PaperDeskError.invalid("笔记编辑器未保留原文。") }
        let addition = "\n**补充** $a+b$"
        editor.insertText(addition, replacementRange: NSRange(location: (source as NSString).length, length: 0))
        settle()
        try switchMode(to: 0)
        guard descendants(host).compactMap({ $0 as? LatexTextView }).contains(where: {
            $0.copySource == source + addition && $0.string.contains("补充 \u{FFFC}")
        }), try model.store.notes(paperID: paper.id).contains(where: { $0.content == source }) else {
            throw PaperDeskError.invalid("预览未显示最新修改或意外覆盖了已保存的笔记。")
        }
        print("PASS: note sheet previews Markdown, math, quotes and tables while preserving literal source")
    }

    /// Regression coverage for the image region returned by an equation link.
    /// This intentionally stays independent from the reader window test above
    /// so a crop regression is caught even when PDFView layout is unavailable.
    private static func checkEquationBounds(in directory: URL) throws {
        let source = directory.appendingPathComponent("Equation bounds fixture.pdf")
        try writeEquationBoundsFixture(at: source)
        guard let document = PDFDocument(url: source), document.pageCount == 1,
              let page = document.page(at: 0) else {
            throw PaperDeskError.invalid("公式范围自检没有打开合成 PDF。")
        }
        let targets = EquationIndex.build(document: document)
        guard let first = targets["9.1"], let second = targets["9.2"], let third = targets["9.3"] else {
            throw PaperDeskError.invalid("公式范围自检没有找到三个合成编号：\(targets.keys.sorted())")
        }

        let firstExpected = try equationFixtureBounds("alpha = beta + gamma", on: page)
            .union(try equationFixtureBounds("delta = epsilon / zeta", on: page))
            .union(try equationFixtureBounds("(9.1)", on: page))
        let secondExpected = try equationFixtureBounds("x = (a + b) / (c + d) + sqrt(q)", on: page)
            .union(try equationFixtureBounds("(9.2)", on: page))
        let thirdExpected = try equationFixtureBounds("N", on: page)
            .union(CGRect(x: 214, y: 308, width: 92, height: 1))
            .union(try equationFixtureBounds("--------", on: page))
            .union(try equationFixtureBounds("D", on: page))
            .union(try equationFixtureBounds("(9.3)", on: page))
        let firstAfter = try equationFixtureBounds("Context after the first display.", on: page)
        let secondAfter = try equationFixtureBounds("A nearby sentence must stay outside the captured region.", on: page)
        let thirdAfter = try equationFixtureBounds("The line below is ordinary prose and must not be included.", on: page)

        guard equationBoundsContain(first.bounds, firstExpected),
              equationBoundsContain(second.bounds, secondExpected),
              equationBoundsContain(third.bounds, thirdExpected) else {
            throw PaperDeskError.invalid("公式范围自检发现公式或右侧编号被截断。9.1=\(first.bounds), 9.2=\(second.bounds), 9.3=\(third.bounds)")
        }
        guard first.bounds.minY > firstAfter.maxY + 4,
              second.bounds.minY > secondAfter.maxY + 4,
              third.bounds.minY > thirdAfter.maxY + 4 else {
            throw PaperDeskError.invalid("公式范围自检把相邻正文一起截进了预览。9.1=\(first.bounds), after=\(firstAfter); 9.2=\(second.bounds), after=\(secondAfter); 9.3=\(third.bounds), after=\(thirdAfter)")
        }
        print("PASS: equation preview bounds include multiline formulas, fractions and detached labels without adjacent prose")
    }
}
