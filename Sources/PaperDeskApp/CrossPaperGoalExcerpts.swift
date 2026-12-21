import Foundation
import PaperDeskCore
import PaperDeskStorage

/// A small, user-approved piece of text from another paper that may be
/// supplied to the goal planner. The source PDF and the captured selection
/// remain frozen so a later planner run cannot silently widen the grant.
struct CrossPaperGoalExcerpt: Identifiable, Equatable, Sendable {
    let id: String
    let sourcePaper: Paper
    let selection: ReadingSelection

    init(sourcePaper: Paper, selection: ReadingSelection) {
        self.id = selection.id
        self.sourcePaper = sourcePaper
        self.selection = selection
    }

    var text: String {
        selection.context.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A compact page label for the UI. A single-page selection keeps the
    /// document's own label. Multi-page selections use one-based PDF indexes.
    var pageDescription: String {
        let pageIndexes = Set(selection.context.regions.map(\.pageIndex) + [selection.context.pageIndex]).sorted()
        guard pageIndexes.count > 1 else {
            let label = selection.context.pageLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            return label.isEmpty ? String(selection.context.pageIndex + 1) : label
        }
        var parts: [String] = []
        var start = pageIndexes[0]
        var end = start
        for page in pageIndexes.dropFirst() {
            if page == end + 1 {
                end = page
            } else {
                parts.append(start == end ? String(start + 1) : "\(start + 1)–\(end + 1)")
                start = page
                end = page
            }
        }
        parts.append(start == end ? String(start + 1) : "\(start + 1)–\(end + 1)")
        return parts.joined(separator: ", ")
    }
}

struct CrossPaperGoalExcerptGrants {
    let targetDocumentHash: String
    var excerpts: [CrossPaperGoalExcerpt]
}

extension AppModel {
    private static let maximumGoalExcerptCount = 4
    private static let maximumGoalExcerptCharacters = 3_000

    /// Returns manual text selections that can be attached to a goal in the
    /// destination paper. It reads the source paper's saved state directly,
    /// so the source paper need not be the paper currently open in the reader.
    func attachedGoalExcerptCandidates(from source: Paper, to target: Paper) throws -> [CrossPaperGoalExcerpt] {
        guard source.id != target.id else {
            throw PaperDeskError.invalid(L("来源文献和目标文献必须不同。", "The source and target papers must be different."))
        }
        let currentSource = try store.paper(id: source.id)
        guard currentSource.fileHash == source.fileHash else {
            throw PaperDeskError.conflict(L("来源文献的 PDF 已更换，请重新选择原文。", "The source paper's PDF changed. Select the passage again."))
        }
        let currentTarget = try store.paper(id: target.id)
        guard currentTarget.fileHash == target.fileHash else {
            throw PaperDeskError.conflict(L("目标文献的 PDF 已更换，请重新打开目标。", "The target paper's PDF changed. Reopen the target paper."))
        }
        let state = try store.readingState(paperID: currentSource.id)
        guard state.documentHash == currentSource.fileHash else {
            throw PaperDeskError.conflict(L("来源文献的阅读记录版本已变化。", "The source reading state belongs to another PDF version."))
        }
        return state.selections.compactMap { selection in
            guard !selection.isAI,
                  let excerpt = try? validatedGoalExcerpt(CrossPaperGoalExcerpt(sourcePaper: currentSource,
                    selection: selection), source: currentSource, state: state) else { return nil }
            return excerpt
        }
    }

    /// Adds one explicitly chosen source excerpt to the destination paper's
    /// next goal-planning run. Grants are in-memory and never alter either
    /// paper's saved reading state.
    func attachGoalExcerpt(_ excerpt: CrossPaperGoalExcerpt, to target: Paper) throws {
        guard !readingGoalPlanPapers.values.contains(target.id) else {
            throw PaperDeskError.conflict(L("目标正在生成主目标，请生成结束后再调整跨文献摘录。",
                                            "The target is generating a main goal. Adjust cross-paper excerpts after it finishes."))
        }
        let currentTarget = try store.paper(id: target.id)
        guard currentTarget.fileHash == target.fileHash else {
            throw PaperDeskError.conflict(L("目标文献的 PDF 已更换，请重新打开目标。", "The target paper's PDF changed. Reopen the target paper."))
        }
        var grants = readingGoalExcerptGrants[currentTarget.id]
            ?? CrossPaperGoalExcerptGrants(targetDocumentHash: currentTarget.fileHash, excerpts: [])
        try checkGrantTarget(grants, paper: currentTarget)
        let validated = try validatedGoalExcerpt(excerpt, target: currentTarget)
        if grants.excerpts.contains(where: { $0.id == validated.id }) { return }
        guard grants.excerpts.count < Self.maximumGoalExcerptCount else {
            throw PaperDeskError.invalid(L("每个主目标最多附加四段其他文献原文。",
                                           "A main goal can include at most four excerpts from other papers."))
        }
        grants.excerpts.append(validated)
        readingGoalExcerptGrants[currentTarget.id] = grants
    }

    /// Removes a grant from a destination paper. A running planner is
    /// cancelled so it cannot finish with an excerpt the reader just removed.
    func removeGoalExcerpt(id: String, from target: Paper) {
        guard var grants = readingGoalExcerptGrants[target.id],
              let index = grants.excerpts.firstIndex(where: { $0.id == id }) else { return }
        for (jobID, paperID) in readingGoalPlanPapers where paperID == target.id {
            readingGoalPlanJobs[jobID]?.cancel()
        }
        grants.excerpts.remove(at: index)
        if grants.excerpts.isEmpty {
            readingGoalExcerptGrants.removeValue(forKey: target.id)
        } else {
            readingGoalExcerptGrants[target.id] = grants
        }
    }

    /// Returns the in-memory grants for display, including grants that have
    /// become stale. The planner uses `resolveGoalExcerpts` instead.
    func goalExcerptGrants(for target: Paper) -> [CrossPaperGoalExcerpt] {
        readingGoalExcerptGrants[target.id]?.excerpts ?? []
    }

    /// Revalidates every grant against the current library before a planner
    /// may include it in a prompt. A stale grant fails closed and is removed
    /// by the caller or shown to the reader for review.
    func resolveGoalExcerpts(for target: Paper) throws -> [CrossPaperGoalExcerpt] {
        let currentTarget = try store.paper(id: target.id)
        guard currentTarget.fileHash == target.fileHash else {
            throw PaperDeskError.conflict(L("目标文献的 PDF 已更换，请重新打开目标。", "The target paper's PDF changed. Reopen the target paper."))
        }
        guard let grants = readingGoalExcerptGrants[target.id] else { return [] }
        try checkGrantTarget(grants, paper: currentTarget)
        return try grants.excerpts.map { try validatedGoalExcerpt($0, target: currentTarget) }
    }

    private func checkGrantTarget(_ grants: CrossPaperGoalExcerptGrants, paper: Paper) throws {
        guard grants.targetDocumentHash == paper.fileHash else {
            throw PaperDeskError.conflict(L("目标文献的 PDF 已更换。请移除旧摘录并重新附上。",
                                            "The target PDF changed. Remove the old excerpts and attach them again."))
        }
    }

    private func validatedGoalExcerpt(_ excerpt: CrossPaperGoalExcerpt,
                                      target: Paper) throws -> CrossPaperGoalExcerpt {
        guard excerpt.sourcePaper.id != target.id else {
            throw PaperDeskError.invalid(L("来源文献和目标文献必须不同。", "The source and target papers must be different."))
        }
        let source = try store.paper(id: excerpt.sourcePaper.id)
        guard source.fileHash == excerpt.sourcePaper.fileHash else {
            throw PaperDeskError.conflict(L("跨文献摘录对应的来源 PDF 已更换。", "The PDF containing this excerpt changed."))
        }
        let state = try store.readingState(paperID: source.id)
        guard state.selections.first(where: { $0.id == excerpt.id }) == excerpt.selection else {
            throw PaperDeskError.conflict(L("这段摘录已从来源文献移除或改变，请重新选择。",
                                            "This excerpt was removed or changed in the source paper. Select it again."))
        }
        return try validatedGoalExcerpt(excerpt, source: source, state: state)
    }

    private func validatedGoalExcerpt(_ excerpt: CrossPaperGoalExcerpt, source: Paper,
                                      state: PaperReadingState) throws -> CrossPaperGoalExcerpt {
        let selection = excerpt.selection
        let context = selection.context
        guard !selection.isAI,
              state.documentHash == source.fileHash,
              context.paperID == source.id,
              context.documentHash == source.fileHash,
              context.imageRelativePath == nil else {
            throw PaperDeskError.conflict(L("只能附加当前 PDF 版本中的手动文字选区。",
                                            "Only a manual text selection from the current PDF version can be attached."))
        }
        let text = context.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.maximumGoalExcerptCharacters, text.utf8.count <= 12_000 else {
            throw PaperDeskError.invalid(L("跨文献摘录必须包含不超过 3,000 字的文字。",
                                           "A cross-paper excerpt must contain between 1 and 3,000 characters of text."))
        }
        guard context.pageIndex >= 0, context.pageIndex < source.pageCount,
              !context.regions.isEmpty,
              context.regions.allSatisfy({ region in
                  region.pageIndex >= 0 && region.pageIndex < source.pageCount
                      && region.x.isFinite && region.y.isFinite
                      && region.width.isFinite && region.height.isFinite
                      && region.width > 0 && region.height > 0
              }) else {
            throw PaperDeskError.conflict(L("跨文献摘录的页码或位置已经失效。",
                                            "The page or location for this cross-paper excerpt is no longer valid."))
        }
        guard let storedContext = try store.context(id: selection.id), storedContext == context else {
            throw PaperDeskError.conflict(L("这段跨文献摘录已从来源文献的阅读记录中移除或改变。",
                                            "This cross-paper excerpt was removed or changed in the source paper's reading record."))
        }
        return excerpt
    }
}
