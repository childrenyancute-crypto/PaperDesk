import AppKit

/// Applies the small Markdown subset commonly produced in PaperDesk answers.
///
/// This runs after the answer has been turned into an attributed string. It
/// therefore changes only how Markdown punctuation is displayed and keeps
/// attachments, links, citation metadata, and equation metadata attached to
/// their original content.
@MainActor
enum AnswerMarkdown {
    private static let blockBreaks = try! NSRegularExpression(
        pattern: #"\A(?:\h*\R)+|(?:\R\h*)+\z"#)
    private static let headingPattern = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}(#{1,6})(?:[ \t]+|$)"#, options: [.anchorsMatchLines])
    private static let unorderedListPattern = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}(?:[-+*][ \t]+|-(?=\*\*|__))"#, options: [.anchorsMatchLines])
    private static let orderedListPattern = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}(\d{1,3}[.)])[ \t]+"#, options: [.anchorsMatchLines])
    private static let blockquotePattern = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}>[ \t]+"#, options: [.anchorsMatchLines])
    private static let horizontalRulePattern = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$"#, options: [.anchorsMatchLines])
    private static let boldPattern = try! NSRegularExpression(
        pattern: #"(\*\*|__)[ \t]*([^\r\n]*?\S)[ \t]*\1"#)
    private static let italicPattern = try! NSRegularExpression(
        pattern: #"(?<![a-zA-Z0-9_*])([*_])(?![*_\s])([^\r\n]*?\S)(?<![*_])\1(?![a-zA-Z0-9_*])"#)
    private static let strikePattern = try! NSRegularExpression(
        pattern: #"(?<!~)(~~)(?=\S)([^\r\n]*?\S)\1(?!~)"#)

    private struct CodeSpan {
        let full: NSRange
        let content: NSRange?
    }

    static func apply(to text: NSMutableAttributedString, bodyFont: NSFont, isHeader: Bool = false, inlineOnly: Bool = false) {
        guard text.length > 0 else { return }

        // Display equations are separate views with their own spacing.
        // Keep interior paragraph breaks but don't stack blank lines at the join.
        for match in blockBreaks.matches(in: text.string, range: NSRange(location: 0, length: text.length)).reversed() {
            text.deleteCharacters(in: match.range)
        }
        let value = text.string
        let string = value as NSString
        let code = scanCode(in: string)
        let protected = code.map(\.full)
        let whole = NSRange(location: 0, length: string.length)
        var edits: [(NSRange, String)] = []
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(8, bodyFont.pointSize * 0.92), weight: .regular)
        for span in code {
            guard let content = span.content else { continue }
            text.addAttribute(.font, value: codeFont, range: content)
            edits.append((NSRange(location: span.full.location, length: content.location - span.full.location), ""))
            edits.append((NSRange(location: NSMaxRange(content), length: NSMaxRange(span.full) - NSMaxRange(content)), ""))
        }

        // Work on existing attribute runs to preserve links, inline math and
        // citation attachments. Change length only after all ranges are used.
        func emphasize(_ range: NSRange, scale: CGFloat = 1, italic: Bool = false) {
            text.enumerateAttribute(.font, in: range, options: .longestEffectiveRangeNotRequired) { font, run, _ in
                guard let font = font as? NSFont else { return }
                let transformed = italic
                    ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    : NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                text.addAttribute(.font, value: transformed.withSize(font.pointSize * scale), range: run)
            }
        }
        if isHeader {
            // Resolve CJK fallback fonts before requesting a bold face.
            text.fixFontAttribute(in: whole)
            emphasize(whole)
        }
        let rules = inlineOnly ? [] : horizontalRulePattern.matches(in: value, range: whole).map(\.range)
            .filter { !isProtected($0, in: protected) }
        for rule in rules {
            text.addAttribute(.foregroundColor, value: NSColor.separatorColor, range: rule)
            edits.append((rule, "────────"))
        }
        let literal = protected + rules
        for pattern in [headingPattern, unorderedListPattern, orderedListPattern, blockquotePattern] where !inlineOnly {
            for match in pattern.matches(in: value, range: whole) {
                let marker = match.range
                guard !isProtected(marker, in: literal) else { continue }
                let line = string.lineRange(for: marker)
                let current = text.attribute(.paragraphStyle, at: marker.location, effectiveRange: nil)
                let paragraph = (current as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                    ?? NSMutableParagraphStyle()
                if pattern === headingPattern {
                    let scales: [CGFloat] = [1.34, 1.24, 1.16, 1.10, 1.06, 1.03]
                    emphasize(line, scale: scales[match.range(at: 1).length - 1])
                    paragraph.paragraphSpacingBefore = max(paragraph.paragraphSpacingBefore, bodyFont.pointSize * 0.45)
                    paragraph.paragraphSpacing = max(paragraph.paragraphSpacing, bodyFont.pointSize * 0.18)
                    edits.append((marker, ""))
                } else if pattern === blockquotePattern {
                    paragraph.headIndent = bodyFont.pointSize * 1.25
                    paragraph.firstLineHeadIndent = bodyFont.pointSize * 0.25
                    text.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: marker)
                    edits.append((marker, "▏"))
                } else {
                    if pattern === unorderedListPattern { edits.append((marker, "• ")) }
                    paragraph.headIndent = bodyFont.pointSize * 1.35
                    paragraph.firstLineHeadIndent = 0
                    paragraph.paragraphSpacing = max(paragraph.paragraphSpacing, bodyFont.pointSize * 0.12)
                }
                text.addAttribute(.paragraphStyle, value: paragraph, range: line)
            }
        }
        // Markdown delimiters may surround linked text or math. Only style
        // existing font runs, leaving all attachment and link metadata intact.
        for pattern in [boldPattern, italicPattern, strikePattern] {
            for match in pattern.matches(in: value, range: whole) {
                let content = match.range(at: 2)
                let opening = NSRange(location: match.range.location, length: content.location - match.range.location)
                let closing = NSRange(location: NSMaxRange(content), length: NSMaxRange(match.range) - NSMaxRange(content))
                guard !isProtected(opening, in: literal), !isProtected(closing, in: literal),
                      !isEscaped(at: opening.location, in: string),
                      !isEscaped(at: NSMaxRange(match.range) - match.range(at: 1).length, in: string)
                else { continue }
                if pattern === strikePattern {
                    text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: content)
                } else {
                    emphasize(content, italic: pattern === italicPattern)
                }
                edits += [(opening, ""), (closing, "")]
            }
        }
        // All offsets refer to the original text. Never apply a second edit
        // over a marker consumed by another rule, even on malformed input.
        var boundary = string.length
        for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            guard NSMaxRange(range) <= boundary else { continue }
            text.replaceCharacters(in: range, with: replacement)
            boundary = range.location
        }
        if !code.isEmpty, let end = blockBreaks.matches(in: text.string,
            range: NSRange(location: 0, length: text.length)).last, NSMaxRange(end.range) == text.length {
            text.deleteCharacters(in: end.range)
        }
    }

    static func protectedRanges(in string: NSString) -> [NSRange] {
        scanCode(in: string).map(\.full)
    }

    /// One ordered pass for both inline code and fenced examples. Unclosed
    /// fences keep their delimiters so no part of the source disappears.
    private static func scanCode(in string: NSString) -> [CodeSpan] {
        var spans: [CodeSpan] = []
        var position = 0
        var fence: (marker: String, start: Int, content: Int)?
        while position < string.length {
            let line = string.lineRange(for: NSRange(location: position, length: 0))
            position = NSMaxRange(line)
            let trimmed = string.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = fence {
                if trimmed.hasPrefix(open.marker), trimmed.allSatisfy({ $0 == open.marker.first }) {
                    spans.append(CodeSpan(full: NSRange(location: open.start, length: position - open.start),
                                          content: NSRange(location: open.content, length: line.location - open.content)))
                    fence = nil
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let marker = String(trimmed.prefix { $0 == trimmed.first })
                if !trimmed.dropFirst(marker.count).contains(marker) {
                    fence = (marker, line.location, position)
                    continue
                }
            }
            var cursor = line.location
            var start: NSRange?
            while cursor < position {
                guard string.character(at: cursor) == 96, !isEscaped(at: cursor, in: string) else {
                    cursor += 1
                    continue
                }
                let tick = cursor
                while cursor < position && string.character(at: cursor) == 96 { cursor += 1 }
                if let open = start {
                    guard cursor - tick == open.length else { continue }
                    spans.append(CodeSpan(full: NSRange(location: open.location, length: cursor - open.location),
                                          content: NSRange(location: NSMaxRange(open), length: tick - NSMaxRange(open))))
                    start = nil
                } else {
                    start = NSRange(location: tick, length: cursor - tick)
                }
            }
        }
        if let fence {
            spans.append(CodeSpan(full: NSRange(location: fence.start, length: string.length - fence.start), content: nil))
        }
        return spans
    }

    private static func isProtected(_ range: NSRange, in protected: [NSRange]) -> Bool {
        protected.contains { NSIntersectionRange($0, range).length > 0 }
    }

    private static func isEscaped(at location: Int, in string: NSString) -> Bool {
        var slashes = 0
        var cursor = location - 1
        while cursor >= 0, string.character(at: cursor) == 92 {
            slashes += 1
            cursor -= 1
        }
        return slashes % 2 == 1
    }
}
