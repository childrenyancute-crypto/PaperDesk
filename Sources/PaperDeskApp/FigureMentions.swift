import Foundation

/// Finds references to numbered figures in an answer.
///
/// The returned label is the figure number without the words "图", "Fig." or
/// "Figure".  A subfigure is preferred when the paper index contains a label
/// such as `1a`.  When the index only contains `1`, `图 1(a)` remains a link to
/// the whole figure.
enum FigureMentions {
    private static let number = #"(?:[A-Za-z][.．])?[0-9]+(?:[.．][0-9]+)*(?:[A-Za-z])?"#

    private static let explicitParts = try! NSRegularExpression(
        pattern: #"(?:[图圖]|(?<![A-Za-z])Fig(?:ure)?s?\.?)\h*[（(]?\h*("# + number +
            #")(?![A-Za-z0-9]|[.．][0-9])(?:\h*[)）])?(?:\h*[（(]\h*([A-Za-z])\h*[)）])?"#,
        options: [.caseInsensitive])

    private static let bareListItem = try! NSRegularExpression(
        pattern: #"\h*(?:[,，、;；]|\band\b|\bor\b|与|和|及|至|到)\h*[（(]?\h*("# + number +
            #")(?![A-Za-z0-9]|[.．][0-9])(?:\h*[)）])?(?:\h*[（(]\h*([A-Za-z])\h*[)）])?"#,
        options: [.caseInsensitive])

    private static let subfigureOnly = try! NSRegularExpression(
        pattern: #"\h*[,，、;；]\h*([（(]\h*([A-Za-z])\h*[)）])"#,
        options: [.caseInsensitive])

    /// Returns links for verified figure labels only.  The caller supplies the
    /// paper-local index, so ordinary numbers and unverified figure mentions
    /// remain ordinary text.
    static func find(in text: String, verifiedLabels: Set<String>) -> [EquationMention] {
        guard !verifiedLabels.isEmpty,
              text.unicodeScalars.contains(where: { $0.value >= 48 && $0.value <= 57 }) else {
            return []
        }

        let labels = Set(verifiedLabels.map(normalizedLabel))
        let ns = text as NSString
        let wholeRange = NSRange(location: 0, length: ns.length)
        var results: [EquationMention] = []

        func append(parts: NSTextCheckingResult, range: NSRange, allowBare: Bool = false) {
            guard parts.numberOfRanges > 1,
                  let labelRange = Range(parts.range(at: 1), in: text) else { return }
            let raw = normalizedLabel(String(text[labelRange]))
            let split = splitFigureLabel(raw)
            let base = split.base
            let inlineSuffix = split.suffix
            let suffix = inlineSuffix.isEmpty ? subfigureLabel(parts, at: 2, in: text) : inlineSuffix
            guard labels.contains(base) || labels.contains(base + suffix) else { return }

            let selected = labels.contains(base + suffix) ? base + suffix : base
            var linkRange = NSIntersectionRange(range, wholeRange)
            // Shared-prefix items such as "图1、2" should link only the bare
            // second label, without the list punctuation. Explicit matches
            // keep the complete "图"/"Fig." prefix.
            if allowBare {
                linkRange = NSRange(location: parts.range(at: 1).location,
                                    length: NSMaxRange(range) - parts.range(at: 1).location)
            }
            while linkRange.length > 0 {
                let last = ns.character(at: NSMaxRange(linkRange) - 1)
                guard last == 32 || last == 9 else { break }
                linkRange.length -= 1
            }
            guard linkRange.length > 0 else { return }
            if !allowBare, !isValidChineseFigurePrefix(at: range.location, in: text) {
                return
            }
            results.append(EquationMention(range: linkRange, label: selected))
        }

        for match in explicitParts.matches(in: text, range: wholeRange) {
            let parts = match
            let count = results.count
            append(parts: parts, range: match.range)
            guard results.count > count else { continue }

            // "Fig. 1 and 2" and "图 1、2" share the first prefix.  Only an
            // immediately adjacent delimited item is accepted.
            var cursor = NSMaxRange(match.range)
            while cursor < ns.length,
                  let item = bareListItem.firstMatch(in: text, options: .anchored,
                                                     range: NSRange(location: cursor, length: ns.length - cursor)) {
                append(parts: item, range: item.range, allowBare: true)
                cursor = NSMaxRange(item.range)
            }

            // "图 1(a)、(b)" has no second number.  Preserve the parent figure
            // link unless an indexed 1b target exists.
            let rawLabel = parts.numberOfRanges > 1
                ? normalizedLabel(ns.substring(with: parts.range(at: 1))) : ""
            let baseLabel = splitFigureLabel(rawLabel).base
            guard !baseLabel.isEmpty else { continue }
            var subCursor = NSMaxRange(match.range)
            while subCursor < ns.length,
                  let item = subfigureOnly.firstMatch(in: text, options: .anchored,
                                                      range: NSRange(location: subCursor, length: ns.length - subCursor)) {
                let suffix = subfigureLabel(item, at: 2, in: text)
                guard labels.contains(baseLabel + suffix) else { break }
                let selected = baseLabel + suffix
                results.append(EquationMention(range: item.range(at: 1), label: selected))
                subCursor = NSMaxRange(item.range)
            }
        }

        // Prefer the most specific match when a shared-prefix pass and an
        // explicit pass overlap, then return the original reading order.
        results.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            return $0.range.length > $1.range.length
        }
        var accepted: [EquationMention] = []
        for result in results where !accepted.contains(where: { NSIntersectionRange($0.range, result.range).length > 0 }) {
            accepted.append(result)
        }
        return accepted
    }

    private static func normalizedLabel(_ value: String) -> String {
        value.filter { !$0.isWhitespace && !"（）()".contains($0) }
            .replacingOccurrences(of: "．", with: ".")
            .lowercased()
    }

    private static func splitFigureLabel(_ value: String) -> (base: String, suffix: String) {
        guard let last = value.last, last.isLetter else { return (value, "") }
        let base = String(value.dropLast())
        guard !base.isEmpty, base.last?.isNumber == true else { return (value, "") }
        return (base, String(last))
    }

    private static func subfigureLabel(_ match: NSTextCheckingResult, at index: Int, in text: String) -> String {
        guard match.numberOfRanges > index, match.range(at: index).location != NSNotFound,
              let range = Range(match.range(at: index), in: text) else { return "" }
        return String(text[range]).lowercased()
    }

    private static func isValidChineseFigurePrefix(at location: Int, in text: String) -> Bool {
        guard location > 0 else { return true }
        let ns = text as NSString
        let previous = ns.substring(with: NSRange(location: location - 1, length: 1))
        // "示意图1" and "流程图1" describe a graphic in prose.  A direct
        // reference such as "如图1" or "见图1" remains valid.
        if ["意", "程", "框", "结", "架", "构"].contains(previous) {
            return false
        }
        return true
    }
}
