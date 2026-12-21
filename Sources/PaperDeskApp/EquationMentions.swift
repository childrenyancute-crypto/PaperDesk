import AppKit
import Foundation

/// One set of callbacks and one history for all numbered PDF objects.
/// The prefix keeps Figure 1 distinct from Equation (1) in text and caches.
struct EquationLinks {
    private static let figurePrefix = "figure:"
    let labels: Set<String>
    let figureLabels: Set<String>
    let cacheKey: String
    let open: (String) -> Void
    let preview: (String) -> NSImage?

    static func figureKey(_ number: String) -> String {
        figurePrefix + number.lowercased()
    }

    static func title(for key: String) -> String {
        guard key.hasPrefix(figurePrefix) else { return L("式（\(key)）", "Equation (\(key))") }
        let label = String(key.dropFirst(figurePrefix.count))
        let number = label.first?.isLetter == true ? label.prefix(1).uppercased() + label.dropFirst() : label
        return L("图 \(number)", "Figure \(number)")
    }

    init(labels: Set<String>, open: @escaping (String) -> Void,
         preview: @escaping (String) -> NSImage? = { _ in nil }) {
        self.labels = Set(labels.filter { !$0.hasPrefix(Self.figurePrefix) }.map(EquationMentions.normalizedLabel))
        figureLabels = Set(labels.compactMap {
            $0.hasPrefix(Self.figurePrefix) ? String($0.dropFirst(Self.figurePrefix.count)) : nil
        })
        cacheKey = labels.sorted().joined(separator: ",")
        self.open = open
        self.preview = preview
    }
}

struct EquationMention {
    let range: NSRange
    let label: String
}

/// Finds conservative, human-written references to numbered equations.  The
/// input is prose rather than math blocks, so a formula such as `(x + y)` is
/// never considered.  A bare parenthesized number is accepted only when it is
/// one of the verified labels and is attached to a clear reference word or to
/// a preceding equation mention such as `式（2.17）与（2.19）`.
enum EquationMentions {
    private static let label = #"(?:[A-Za-z][.．])?[0-9]+(?:[.．][0-9]+)*[A-Za-z]?"#
    private static let bracketed = #"[（(]\h*("# + label + #")\h*[)）]"#
    private static let prefix = #"(?:公式|方程(?:式)?|式|\b(?:eq(?:uation)?s?|formula(?:e|s)?)\.?)\h*"#
    private static let lead = try! NSRegularExpression(pattern:
        prefix + "(?:" + bracketed + "|(" + label + #")(?![A-Za-z0-9]|[.．][0-9]))"#,
        options: [.caseInsensitive])
    private static let contextual = try! NSRegularExpression(pattern:
        #"(?:由|代入|根据|参见|见|联立|对照|结合|附录(?:中的)?|\b(?:see|from|using|appendix|in))\h*("# + bracketed + ")",
        options: [.caseInsensitive])
    private static let next = try! NSRegularExpression(pattern:
        #"\h*(?:[,，、;；]|(?:,\h*)?(?:and|or)|与|和|及|至|到|[-–—~～])\h*("# + bracketed + ")",
        options: [.caseInsensitive])

    static func normalizedLabel(_ value: String) -> String {
        value.filter { !$0.isWhitespace && !"（）()".contains($0) }
            .replacingOccurrences(of: "．", with: ".")
    }

    static func find(in text: String, verifiedLabels: Set<String>) -> [EquationMention] {
        guard !verifiedLabels.isEmpty, text.utf8.contains(where: { (48...57).contains($0) }) else { return [] }
        let ns = text as NSString
        let entire = NSRange(location: 0, length: ns.length)
        var results: [EquationMention] = []
        func append(_ labelRange: NSRange, _ linkRange: NSRange, explicit: Bool) {
            let number = normalizedLabel(ns.substring(with: labelRange))
            // A contextual mention "in (2020)" is not reliable evidence of an equation.
            guard verifiedLabels.contains(number),
                  explicit || !(number.count == 4 && Int(number) != nil) else { return }
            results.append(EquationMention(range: linkRange, label: number))
        }
        for pattern in [lead, contextual] {
            for match in pattern.matches(in: text, range: entire) {
                if pattern === lead {
                    let digits = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
                    append(digits, match.range, explicit: true)
                } else {
                    append(match.range(at: 2), match.range(at: 1), explicit: false)
                }
                // Only accept an immediately adjacent list. A sentence break
                // ends it, even when another parenthesized decimal comes later.
                var start = NSMaxRange(match.range)
                while start < ns.length, let following = next.firstMatch(in: text, options: .anchored,
                    range: NSRange(location: start, length: ns.length - start)) {
                    append(following.range(at: 2), following.range(at: 1), explicit: false)
                    start = NSMaxRange(following.range)
                }
            }
        }
        return results.sorted { $0.range.location < $1.range.location }
    }
}
