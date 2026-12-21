import AppKit
import SwiftUI
import PaperDeskCore

extension ReaderSelfCheck {
    static func checkEquationLinks() throws {
        let app = NSApplication.shared
        let labels: Set<String> = ["1", "2.4", "2.5", "3a", "A.3", "2.11", "2.17", "2.19"]
        let examples: [(String, [String])] = [
            ("式（2.4）、（2.5）与式 (1)，再看式 2.11。", ["2.4", "2.5", "1", "2.11"]),
            ("Eq. (3a) and Eqs. (2.17), (2.19). 式（A.3）", ["3a", "2.17", "2.19", "A.3"]),
            ("式（9.1）和式 2.111；小数 2.4，文献 [1]，年份 (2020)。", []),
            ("式（2.4）左边与式（2.4）右边。", ["2.4", "2.4"])
        ]
        for (text, expected) in examples {
            let found = EquationMentions.find(in: text, verifiedLabels: labels).map(\.label)
            guard found == expected else {
                throw PaperDeskError.invalid("Equation link detection: \(text) → \(found), expected \(expected)")
            }
        }
        let refs = "在图 1 里，见 Fig. 1 and 2、图 1(a) 和 Figure 2。图 12、config1、示意图 1。"
        let mentions = FigureMentions.find(in: refs, verifiedLabels: ["1", "2"])
        guard mentions.map(\.label) == ["1", "1", "2", "1", "2"],
              mentions.map({ (refs as NSString).substring(with: $0.range) }) == ["图 1", "Fig. 1", "2", "图 1(a)", "Figure 2"] else {
            throw PaperDeskError.invalid("Figure reference detection failed: \(mentions)")
        }
        let literal = "1. 说明\n-2，`**示例**`，未闭合 **保留\n```\n### code\n- **text**\n```"
        let protectedText = NSMutableAttributedString(string: literal)
        AnswerMarkdown.apply(to: protectedText, bodyFont: .systemFont(ofSize: 16))
        let expectedLiteral = "1. 说明\n-2，**示例**，未闭合 **保留\n### code\n- **text**"
        guard protectedText.string == expectedLiteral else {
            throw PaperDeskError.invalid("Code or literal punctuation was changed")
        }
        var opened: [String] = []
        var previewed: [String] = []
        let figure = EquationLinks.figureKey("1")
        let links = EquationLinks(labels: labels.union([figure]), open: { opened.append($0) }, preview: {
            previewed.append($0)
            return NSImage(size: NSSize(width: 446, height: 142), flipped: false) { rect in
                NSColor.white.setFill()
                NSBezierPath(rect: rect).fill()
                return true
            }
        })
        let source = """
        在图 1 里，**顺序无关**。式（2.4）与（2.5） ⟦1⟧，`式（2.11）`，[式（2.17）](https://example.org)。
        ### 1. 两个传播子
        - **硬展开**把 $m^2$ 当成小量。
        -**软展开**保留分母。`图 1` [图 1](https://example.org) 图 12
        """
        let window = NSWindow(contentRect: NSRect(x: 100, y: 160, width: 620, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: LatexText(source: source,
            citationContextIDs: ["1": "test-source"], showsReferenceLinks: true, equationLinks: links, rendersAnswerMarkdown: true)
            .frame(width: 570))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        func settle(_ seconds: TimeInterval = 0.2) {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
            host.layoutSubtreeIfNeeded()
        }
        func findText(in view: NSView) -> LatexTextView? {
            if let text = view as? LatexTextView { return text }
            for child in view.subviews {
                if let text = findText(in: child) { return text }
            }
            return nil
        }
        settle()
        guard let text = findText(in: host), let storage = text.textStorage,
              let manager = text.layoutManager, let container = text.textContainer else {
            throw PaperDeskError.invalid("Missing rendered equation links.")
        }
        var rendered: [String] = []
        storage.enumerateAttribute(NSAttributedString.Key("PaperDeskEquation"), in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let number = value as? String {
                rendered.append(number)
            }
        }
        guard rendered == [figure, "2.4", "2.5"], text.copySource == source else {
            throw PaperDeskError.invalid("Equation links changed the text or matched code or URLs: \(rendered)")
        }
        let displayed = text.string as NSString
        func font(_ term: String) -> NSFont? {
            let index = displayed.range(of: term).location
            guard index != NSNotFound else { return nil }
            return storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont
        }
        guard !text.string.contains("###"), !text.string.contains("**"),
              text.string.contains("• 硬展开"), text.string.contains("• 软展开"),
              let normal = font("里"), let strong = font("顺序无关"), let title = font("两个传播子"),
              title.pointSize > normal.pointSize, NSFontManager.shared.traits(of: strong).contains(.boldFontMask),
              text.string.contains("\u{FFFC}"), text.string.contains("图 1"),
              !text.string.contains("`图 1`") else {
            throw PaperDeskError.invalid("Markdown formatting or inline attachments lost: \(text.string)")
        }
        print("PASS: heading, emphasis, bullets, math, citations and original copy source")
        for (label, expected) in [("2.4", "2.4"), ("图 1", figure)] {
            let previous = opened
            let digits = (text.string as NSString).range(of: label)
            let glyphs = manager.glyphRange(forCharacterRange: digits, actualCharacterRange: nil)
            let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
            let point = NSPoint(x: rect.midX + text.textContainerOrigin.x, y: rect.midY + text.textContainerOrigin.y)
            let windowPoint = text.convert(point, to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                guard let event = NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                    throw PaperDeskError.invalid("Failed to create an equation pointer event.")
                }
                return event
            }
            let existingWindows = Set(app.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            text.mouseMoved(with: try event(.mouseMoved))
            settle(0.65)
            guard previewed.last == expected, opened == previous,
                  app.windows.contains(where: { $0.isVisible && !existingWindows.contains(ObjectIdentifier($0)) }) else {
                throw PaperDeskError.invalid("Equation hover did not request the expected preview: \(previewed)")
            }
            func previewImage(in view: NSView) -> NSImageView? {
                if let image = view as? NSImageView, image.image != nil { return image }
                for child in view.subviews {
                    if let image = previewImage(in: child) { return image }
                }
                return nil
            }
            guard let popover = app.windows.first(where: { $0.isVisible && !existingWindows.contains(ObjectIdentifier($0)) }),
                  let content = popover.contentView, let imageView = previewImage(in: content),
                  imageView.imageScaling == .scaleProportionallyUpOrDown,
                  imageView.visibleRect.insetBy(dx: -1, dy: -1).contains(imageView.bounds),
                  imageView.bounds.width >= min(600, (window.screen?.visibleFrame.width ?? 960) * 0.65),
                  popover.screen?.visibleFrame.contains(popover.frame.insetBy(dx: 3, dy: 3)) == true else {
                throw PaperDeskError.invalid("The equation preview is clipped or too small.")
            }
            app.postEvent(try event(.leftMouseDown), atStart: false)
            app.postEvent(try event(.leftMouseUp), atStart: false)
            let deadline = Date().addingTimeInterval(0.25)
            while let event = app.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            guard opened == previous + [expected] else { throw PaperDeskError.invalid("Equation click did not open exactly one target: \(opened)") }
        }
        print("PASS: multilingual equation links, hover and click preserve code, citation, URL and copy semantics")
        try checkAnswerTableRendering()
    }

    private static func checkAnswerTableRendering() throws {
        let source = #"""
        ### 展开顺序

        | 取哪一项 | 被积函数 | 圈积分里还剩什么尺度 |
        |---|:---:|---:|
        | **式（A.1）**的软区首项 | $\frac{1}{(k_E^2+m^2)^2}$ | 还剩质量 $m$ ⟦1⟧ |
        | 再做硬展开，取重叠首项 | $\frac{1}{(k_E^2)^2}$ | 积遍全空间时没有尺度 |

        ** 试算 ** `式（A.1） $x$ ⟦1⟧`
        """#
        let pipes = #"行内代码 | 绝对值 | 字面竖线"# + "\r\n:---|---:|:---:\r\n" + #"`a|b` | $|x|$ | a\|b"#
        guard case .table(let sample) = AnswerTable.blocks(pipes).first,
              sample.alignments == [.leading, .trailing, .center],
              sample.rows.last == ["`a|b`", "$|x|$", "a|b"] else {
            throw PaperDeskError.invalid("Table parser split protected pipes or failed CRLF alignment.")
        }
        for plain in ["```markdown\n| A | B |\n|---|---|\n```", "| A | B |\n| --- |\n正文", "x | y"] {
            guard AnswerTable.blocks(plain) == [.prose(plain)] else {
                throw PaperDeskError.invalid("Fenced or malformed tables should remain intact.")
            }
        }
        var opened: [String] = []
        let links = EquationLinks(labels: ["A.1"], open: { opened.append($0) }, preview: { _ in nil })
        let window = NSWindow(contentRect: NSRect(x: 100, y: 120, width: 340, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: LatexText(source: source,
            citationContextIDs: ["1": "table-source"], showsReferenceLinks: true,
            equationLinks: links, rendersAnswerMarkdown: true).frame(width: 340))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [LatexTextView] {
            if let text = view as? LatexTextView { return [text] }
            return view.subviews.flatMap(views)
        }
        let all = views(host)
        let cells = all.filter { $0.string != "展开顺序" && !$0.string.hasPrefix("试算") }
        let equationKey = NSAttributedString.Key("PaperDeskEquation")
        guard all.count == 11, all.allSatisfy({ $0.copySource == source }),
              cells.count == 9, !all.contains(where: { $0.string.contains("|") || $0.string.contains("**") }),
              let prose = all.first(where: { $0.string.contains("试算") }),
              prose.string == "试算 式（A.1） $x$ ⟦1⟧",
              let literal = prose.textStorage, let codeStart = literal.string.firstIndex(of: "A"),
              let codeFont = literal.attribute(.font, at: codeStart.utf16Offset(in: literal.string), effectiveRange: nil) as? NSFont,
              codeFont.isFixedPitch, literal.attribute(equationKey, at: codeStart.utf16Offset(in: literal.string), effectiveRange: nil) == nil,
              let label = cells.first(where: { $0.string.contains("软区首项") }),
              label.textStorage?.attribute(equationKey, at: 0, effectiveRange: nil) as? String == "A.1",
              let header = cells.first(where: { $0.string == "被积函数" }) else {
            throw PaperDeskError.invalid("The table lost a cell, source text, code protection or the A.1 link.")
        }
        let fractions = cells.filter { $0.string == "\u{FFFC}" }
        let x = header.convert(header.bounds, to: host).midX
        guard fractions.count == 2, fractions.allSatisfy({ view in
            guard let attachment = view.textStorage?.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment,
                  let size = attachment.attachmentCell?.cellSize() else { return false }
            return abs(view.convert(view.bounds, to: host).midX - x) < 1
                && size.width <= view.bounds.width + 1 && size.height <= view.bounds.height + 1
        }), cells.first(where: { $0.string.hasPrefix("还剩质量") })?.string.filter({ $0 == "\u{FFFC}" }).count == 2 else {
            throw PaperDeskError.invalid("Narrow table clipped or misaligned the fractions or lost the citation.")
        }
        guard let manager = label.layoutManager, let container = label.textContainer else {
            throw PaperDeskError.invalid("Missing cell layout.")
        }
        let glyphs = manager.glyphRange(forCharacterRange: (label.string as NSString).range(of: "A.1"), actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        let location = label.convert(NSPoint(x: rect.midX + label.textContainerOrigin.x,
                                            y: rect.midY + label.textContainerOrigin.y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw PaperDeskError.invalid("Missing table click event.") }
            NSApp.postEvent(event, atStart: false)
        }
        let deadline = Date().addingTimeInterval(0.25)
        while let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        guard opened == ["A.1"] else { throw PaperDeskError.invalid("Equation link in a table did not open.") }
        print("PASS: table alignment, narrow fractions, A.1 click, literal code, citations, and full original copy source")
    }
}
