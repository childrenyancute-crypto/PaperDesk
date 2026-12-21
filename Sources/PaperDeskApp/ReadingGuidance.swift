import Foundation

/// The original archived answer remains the source of truth. Only its short,
/// separate closing line is eligible for inline styling and reminder history.
enum ReadingGuidance {
    static let prefix = "就你的目标而言，"

    static func tail(in answer: String) -> String? {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endOfBody = text.lastIndex(where: { $0.isNewline }) else { return nil }
        let line = text[text.index(after: endOfBody)...]
        guard line.hasPrefix(prefix), line.count > prefix.count, line.count <= 160,
              line.utf8.count <= 800 else { return nil }
        return String(line)
    }
}
