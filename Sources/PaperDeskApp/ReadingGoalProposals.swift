import Foundation
import PaperDeskCore

struct ReadingGoalProposalOption: Codable, Equatable {
    let title: String
    let reason: String?
    var completion: String? = nil
    var sourceLabel: String? = nil
    var source: ReadingGoalSource? = nil
    var existingTaskID: String? = nil
    /// Exact paper locations that support a main-goal option. `nil` means a
    /// replacement did not provide new evidence; an empty array explicitly
    /// clears previously stored anchors.
    var evidenceAnchors: [ReadingGoalEvidence]? = nil
}

struct ReadingGoalProposalSelection {
    let optionIndex: Int
    let title: String
    var understanding: String? = nil
    var completionCriteria: String? = nil
}

enum ReadingGoalProposalScope: Codable, Equatable {
    case overall
    case subgoal(parent: ReadingGoalLink, parentTitle: String, question: String)
    case firstLayer(parent: ReadingGoalLink, parentTitle: String)
}

struct ReadingGoalProposal: Codable {
    let id: String
    let paperTitle: String
    let clientName: String?
    var options: [ReadingGoalProposalOption]
    var source: ReadingGoalSource
    var scope: ReadingGoalProposalScope
    var revision = 1
    var motivation: String? = nil
    var answer: String? = nil
    var sourceLabels: [String] = []
    var initialSubgoals: [ReadingGoalProposalOption]? = nil
    var referenceOrigin: ReadingGoalReferenceOrigin? = nil

    var isFinalTaskDraft: Bool { scope == .overall && motivation != nil }

    var isSubgoal: Bool { parentTitle != nil }

    var parentLink: ReadingGoalLink? {
        switch scope {
        case .overall: return nil
        case .subgoal(let parent, _, _), .firstLayer(let parent, _): return parent
        }
    }

    var parentTitle: String? {
        switch scope {
        case .overall: return nil
        case .subgoal(_, let title, _), .firstLayer(_, let title): return title
        }
    }

    var supportsMultiple: Bool {
        if case .firstLayer = scope { return true }
        return false
    }
}

enum ReadingGoalProposalStatus: Equatable {
    case pending
    case accepted(link: ReadingGoalLink, title: String)
    case cancelled
    case withdrawn
}

struct ReadingGoalProposalRecord {
    var proposal: ReadingGoalProposal
    let originalOptions: [ReadingGoalProposalOption]
    var status: ReadingGoalProposalStatus = .pending
}

/// The storage target deliberately stores opaque JSON. Keep the envelope in
/// the app target so revisions can retain the original option list without
/// coupling PaperDeskStorage to the proposal model.
private struct StoredReadingGoalProposal: Codable {
    let proposal: ReadingGoalProposal
    let originalOptions: [ReadingGoalProposalOption]
}

struct ReadingGoalReviewRequest: Equatable {
    let paperID: String
    let proposalID: String
    private let id = UUID()
}

enum ReadingGoalCreationRequest {
    case main, child, automatic

    // Match direct requests only. Keep the reader's own wording in the
    // fallback draft so no additional interpretation becomes an objective.
    init?(_ question: String) {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let qualifier = #"(?:(?:请你?|帮我|麻烦|能否|能不能|我们先|先来|先|直接|给我|我想|可以|为这篇(?:论文|文献))\s*)"#
        let count = #"(?:一个|一条|个|这篇(?:论文|文献)的|第[一二三四五六七八九十0-9]+个)?"#
        let name = #"(主目标|阅读目标|子目标|小目标|子任务|小任务|目标|任务)"#
        let action = #"(?:创建|建立|新建|添加|新增|设立|设定|设置|生成|开始|安排)(?:并解决|和解决)?"#
        let direct = "^" + qualifier + "*" + action + #"[\s的]*"# + count + #"[\s]*"# + name
            + #"(?:$|[，,。；;：:！!？?\s]|是|为|来|用来|把|学习|理解|弄懂)"#
        let adopt = #"(?:^|[，,。；;]\s*)(?:请|先)?\s*(?:把.{1,100}?)?\s*(?:作为|记为|设为|列为)"#
            + count + name + #"(?:$|[，,。；;：:\s])"#
        let negative = #"(?:不用|无需|不要|不必|不想|不需要|别|暂不|先不)\s*(?:帮我|再|先)?\s*(?:创建|建立|新建|添加|新增|设立|设定|设置|生成|开始|安排|作为|记为|设为|列为)"#
        guard text.range(of: negative, options: .regularExpression) == nil else { return nil }
        let english = #"^(?:please\s+)?(?:create|add|set up|start)\s+(?:a\s+|an\s+|the\s+)?(?:new\s+)?(?:reading\s+)?(sub[- ]?(?:goal|task)|main\s+goal|goal|task)\b"#
        for pattern in [direct, adopt, english] {
            guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            switch text[range].lowercased() {
            case "主目标", "阅读目标", "main goal": self = .main
            case "子目标", "小目标", "子任务", "小任务", "subgoal", "sub-goal", "sub goal", "subtask", "sub-task", "sub task": self = .child
            default: self = .automatic
            }
            return
        }
        return nil
    }
}

extension AppModel {
    /// Pending child proposals for one exact goal.  The parent task remains
    /// part of each proposal's scope; filtering by goal ID here intentionally
    /// avoids flattening proposals from another goal while still allowing a
    /// tree to show proposals attached to different tasks under that goal.
    /// Records are returned in durable creation order, with the proposal ID as
    /// a deterministic tie-breaker for legacy rows.
    func pendingChildReadingProposals(goalID: String) -> [ReadingGoalProposal] {
        let pending = readingGoalProposals.values.filter { record in
            record.status == .pending && record.proposal.parentLink?.goalID == goalID
                && proposalParentIsOpen(record.proposal)
        }.map(\.proposal)
        var order: [String: Int] = [:]
        for (index, id) in readingGoalProposalOrder.enumerated() where order[id] == nil {
            order[id] = index
        }
        return pending.sorted { lhs, rhs in
            let left = order[lhs.id] ?? Int.max
            let right = order[rhs.id] ?? Int.max
            if left != right { return left < right }
            return lhs.id < rhs.id
        }
    }

    /// Restores pending external proposals, including standalone main goals.
    /// A changed PDF or unavailable parent cannot restore an actionable draft.
    func restoreReadingGoalProposalDrafts() throws {
        for data in try store.readingGoalProposalDrafts() {
            guard let stored = try? JSONDecoder().decode(StoredReadingGoalProposal.self, from: data),
                  !stored.proposal.options.isEmpty,
                  !stored.proposal.isFinalTaskDraft,
                  !readingGoalProposals.keys.contains(stored.proposal.id),
                  (try? store.paper(id: stored.proposal.source.paperID).fileHash) == stored.proposal.source.documentHash,
                  stored.proposal.scope == .overall || proposalParentIsOpen(stored.proposal) else { continue }
            readingGoalProposals[stored.proposal.id] = ReadingGoalProposalRecord(
                proposal: stored.proposal, originalOptions: stored.originalOptions)
            readingGoalProposalOrder.append(stored.proposal.id)
        }
    }

    var hasConfirmedReadingTaskForSelectedPaper: Bool {
        guard let selectedPaper else { return false }
        return hasConfirmedReadingTask(paperID: selectedPaper.id)
    }

    func hasConfirmedReadingTask(paperID: String) -> Bool {
        goalSessions.contains { $0.source.paperID == paperID && $0.isDocumentBasedFinalTask }
    }

    var hasPendingFinalReadingTask: Bool {
        selectedPaper.flatMap { pendingFinalReadingTask(paperID: $0.id) } != nil
    }

    func pendingFinalReadingTask(paperID: String) -> ReadingGoalProposal? {
        guard !hasConfirmedReadingTask(paperID: paperID) else { return nil }
        return readingGoalProposals.values.first {
            $0.status == .pending && $0.proposal.isFinalTaskDraft && $0.proposal.source.paperID == paperID
        }?.proposal
    }

    func pendingOverallReadingProposals(paperID: String) -> [ReadingGoalProposal] {
        readingGoalProposals.values.filter {
            $0.status == .pending && $0.proposal.scope == .overall && $0.proposal.source.paperID == paperID
        }.map(\.proposal).sorted { lhs, rhs in
            if lhs.isFinalTaskDraft != rhs.isFinalTaskDraft { return lhs.isFinalTaskDraft }
            return lhs.id < rhs.id
        }
    }

    private func proposalParentIsOpen(_ proposal: ReadingGoalProposal) -> Bool {
        guard let parent = proposal.parentLink,
              let goal = goalSessions.first(where: { $0.id == parent.goalID }),
              goal.completedAt == nil, goal.source.paperID == proposal.source.paperID,
              goal.source.documentHash == proposal.source.documentHash else { return false }
        guard let taskID = parent.taskID else { return true }
        return goal.tasks.contains {
            $0.id == taskID && $0.resolvedAt == nil && $0.source.paperID == proposal.source.paperID
                && $0.source.documentHash == proposal.source.documentHash
        }
    }

    func restoreFinalReadingTaskDrafts() throws {
        for data in try store.readingFinalTaskDrafts() {
            guard let draft = try? JSONDecoder().decode(ReadingGoalProposal.self, from: data),
                  draft.isFinalTaskDraft, !draft.options.isEmpty,
                  !hasConfirmedReadingTask(paperID: draft.source.paperID),
                  (try? store.paper(id: draft.source.paperID).fileHash) == draft.source.documentHash else { continue }
            readingGoalProposals[draft.id] = ReadingGoalProposalRecord(proposal: draft, originalOptions: draft.options)
        }
    }

    private func persistReadingGoalProposal(_ proposal: ReadingGoalProposal,
                                            originalOptions: [ReadingGoalProposalOption]) throws {
        guard !proposal.isFinalTaskDraft else { return }
        guard proposal.scope == .overall || proposalParentIsOpen(proposal),
              try store.paper(id: proposal.source.paperID).fileHash == proposal.source.documentHash else {
            throw PaperDeskError.conflict(L("上级目标或文献版本已变化。", "The parent goal or paper version has changed."))
        }
        let stored = StoredReadingGoalProposal(proposal: proposal, originalOptions: originalOptions)
        try store.saveReadingGoalProposalDraft(proposalID: proposal.id, data: JSONEncoder().encode(stored),
                                               notifyPaperID: proposal.source.paperID)
    }

    private func clearPersistedReadingGoalProposal(_ proposal: ReadingGoalProposal) throws {
        guard !proposal.isFinalTaskDraft else { return }
        try store.clearReadingGoalProposalDraft(proposalID: proposal.id)
    }

    private func persistFinalReadingTaskDraft(_ proposal: ReadingGoalProposal) throws {
        guard proposal.isFinalTaskDraft else { return }
        guard !hasConfirmedReadingTask(paperID: proposal.source.paperID),
              try store.paper(id: proposal.source.paperID).fileHash == proposal.source.documentHash else {
            throw PaperDeskError.conflict(L("已保存的主目标已锁定。", "The saved main goal is locked."))
        }
        try store.saveReadingFinalTaskDraft(paperID: proposal.source.paperID, data: JSONEncoder().encode(proposal),
                                           notifyReader: true)
    }

    func showOverallReadingGoalDraft(_ proposal: ReadingGoalProposal) {
        guard proposal.scope == .overall, selectedPaper?.id == proposal.source.paperID else { return }
        readingGoalReviewRequest = ReadingGoalReviewRequest(paperID: proposal.source.paperID, proposalID: proposal.id)
    }

    /// Requests that the currently selected paper reveal a child proposal in
    /// its owning goal tree.  The request is deliberately scoped to the
    /// already-selected source paper: opening a proposal must not switch the
    /// reader away from the paper that produced the question.  A cross-paper
    /// parent is still discoverable through `pendingChildReadingProposals` on
    /// that paper's related goal card.
    private func showChildReadingGoalDraft(_ proposal: ReadingGoalProposal) {
        guard proposal.parentLink != nil, selectedPaper?.id == proposal.source.paperID else { return }
        readingGoalReviewRequest = ReadingGoalReviewRequest(paperID: proposal.source.paperID, proposalID: proposal.id)
    }

    func replaceGeneratedOverallDraft(_ proposal: ReadingGoalProposal, after revision: Int) throws {
        guard var record = readingGoalProposals[proposal.id], record.status == .pending,
              record.proposal.revision == revision else { throw staleReadingGoalProposal() }
        try persistFinalReadingTaskDraft(proposal)
        record.proposal = proposal
        readingGoalProposals[proposal.id] = record
        refreshUnreadWrites()
    }

    private func confirmPlannedTasks(_ proposal: ReadingGoalProposal, selections: [ReadingGoalProposalSelection],
                                    focusedOption: Int, parent: ReadingGoalLink, question: String?,
                                    allowFocusTransfer: Bool = false) throws -> ReadingGoalLink {
        let focus = selections.firstIndex(where: { $0.optionIndex == focusedOption }) ?? -1
        let drafts = selections.enumerated().map { position, selection in
            let option = proposal.options[selection.optionIndex]
            let archived = proposal.source.messageID != nil && position == max(0, focus) ? proposal.source : nil
            var source = option.source ?? proposal.source
            if proposal.supportsMultiple { source.messageID = nil }
            return ReadingGoalTaskDraft(existingTaskID: option.existingTaskID, title: selection.title,
                question: question ?? selection.title, relationship: option.reason,
                completionCriteria: selection.completionCriteria ?? option.completion,
                sourceLabel: option.sourceLabel, source: source, evidenceAnchors: option.evidenceAnchors,
                archivedAnswerSource: archived)
        }
        let resolved = selections.firstIndex(where: { $0.understanding != nil })
        let understanding = resolved.flatMap { selections[$0].understanding }
        let links = try addReadingGoalTasks(drafts, under: parent, understanding: understanding,
                                            resolutionSource: proposal.source, focusedIndex: focus, resolvedIndex: resolved,
                                            allowFocusTransfer: allowFocusTransfer,
                                            consumingChildProposalID: proposal.id)
        guard let link = links.indices.contains(focus) ? links[focus] : links.first else {
            throw PaperDeskError.invalid("No reading task was selected.")
        }
        return link
    }

    func submitReadingGoalProposal(_ proposal: ReadingGoalProposal) throws -> ReadingGoalProposalRecord {
        if let existing = readingGoalProposals[proposal.id] {
            if proposal.id.hasPrefix("project-turn-"), existing.proposal.source.paperID == proposal.source.paperID {
                return existing
            }
            guard existing.proposal.source == proposal.source, existing.proposal.scope == proposal.scope,
                  existing.originalOptions == proposal.options else {
                throw PaperDeskError.conflict(L("这轮已有目标草稿。请用已有的草稿编号更新候选。",
                                               "This turn already has a goal draft. Update its options using the existing proposal ID."))
            }
            return existing
        }

        let record = ReadingGoalProposalRecord(proposal: proposal, originalOptions: proposal.options)
        if proposal.isFinalTaskDraft, let pending = pendingFinalReadingTask(paperID: proposal.source.paperID),
           let existing = readingGoalProposals[pending.id] { return existing }
        try persistFinalReadingTaskDraft(proposal)
        try persistReadingGoalProposal(proposal, originalOptions: record.originalOptions)
        readingGoalProposals[proposal.id] = record
        refreshUnreadWrites()
        if proposal.scope == .overall {
            showOverallReadingGoalDraft(proposal)
        } else {
            readingGoalProposalOrder.append(proposal.id)
            showChildReadingGoalDraft(proposal)
        }
        return record
    }

    func replaceReadingGoalProposal(id: String, revision: Int,
                                    options: [ReadingGoalProposalOption]) throws -> ReadingGoalProposalRecord {
        guard var record = readingGoalProposals[id], record.status == .pending else {
            throw PaperDeskError.conflict(L("这条目标提议已处理。", "This goal proposal has already been handled."))
        }
        let currentRevision = record.proposal.revision
        let updatedOptions: [ReadingGoalProposalOption]
        if record.proposal.isFinalTaskDraft, let previous = record.proposal.options.first {
            updatedOptions = options.prefix(1).map {
                ReadingGoalProposalOption(title: $0.title, reason: $0.reason ?? previous.reason,
                    completion: $0.completion ?? previous.completion, sourceLabel: $0.sourceLabel ?? previous.sourceLabel,
                    source: $0.source ?? previous.source, existingTaskID: nil,
                    evidenceAnchors: $0.evidenceAnchors ?? previous.evidenceAnchors)
            }
        } else if record.proposal.scope == .overall {
            let previous = record.proposal.options
            updatedOptions = options.map { option in
                var updated = option
                let match = previous.first { $0.title == option.title }
                    ?? (options.count == 1 && previous.count == 1 ? previous.first : nil)
                updated.evidenceAnchors = option.evidenceAnchors ?? match?.evidenceAnchors
                return updated
            }
        } else {
            updatedOptions = options
        }
        if currentRevision - 1 == revision, record.proposal.options == updatedOptions { return record }
        guard currentRevision == revision else { throw staleReadingGoalProposal() }
        guard record.proposal.options != updatedOptions else { return record }
        record.proposal.revision += 1
        if record.proposal.options.first?.title != updatedOptions.first?.title {
            record.proposal.initialSubgoals = nil
        }
        record.proposal.options = updatedOptions
        try persistFinalReadingTaskDraft(record.proposal)
        try persistReadingGoalProposal(record.proposal, originalOptions: record.originalOptions)
        readingGoalProposals[id] = record
        refreshUnreadWrites()
        if record.proposal.scope == .overall {
            showOverallReadingGoalDraft(record.proposal)
        } else {
            showChildReadingGoalDraft(record.proposal)
        }
        return record
    }

    func withdrawReadingGoalProposal(id: String, revision: Int) throws -> ReadingGoalProposalRecord {
        guard let record = readingGoalProposals[id] else { throw staleReadingGoalProposal() }
        guard record.proposal.revision == revision else { throw staleReadingGoalProposal() }
        if record.status == .withdrawn { return record }
        guard record.status == .pending else {
            throw PaperDeskError.conflict(L("这条目标提议已处理。", "This goal proposal has already been handled."))
        }
        if record.proposal.isFinalTaskDraft { try store.clearReadingFinalTaskDraft(paperID: record.proposal.source.paperID) }
        return try finishReadingGoalProposal(record, status: .withdrawn)
    }

    func confirmReadingGoalProposal(id: String, revision: Int, title: String) throws {
        let index = readingGoalProposals[id]?.proposal.options.firstIndex(where: { $0.title == title }) ?? 0
        try confirmReadingGoalProposal(id: id, revision: revision,
                                       selections: [ReadingGoalProposalSelection(optionIndex: index, title: title)],
                                       focusedOption: index, scopeExplanation: nil)
    }

    func confirmReadingGoalProposal(id: String, revision: Int, selections: [ReadingGoalProposalSelection],
                                    focusedOption: Int, scopeExplanation: String?) throws {
        guard let record = readingGoalProposals[id], record.status == .pending, record.proposal.revision == revision else {
            throw staleReadingGoalProposal()
        }
        let proposal = record.proposal
        if proposal.scope == .overall {
            guard selectedPaper?.id == proposal.source.paperID else {
                throw PaperDeskError.conflict(L("请在对应文献的目标栏中确认。", "Review this goal in its paper's sidebar."))
            }
        }
        guard let first = selections.first, (proposal.supportsMultiple || selections.count == 1),
              Set(selections.map(\.optionIndex)).count == selections.count,
              selections.allSatisfy({ proposal.options.indices.contains($0.optionIndex) &&
                !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw PaperDeskError.invalid(L("请输入一个阅读目标。", "Enter a reading goal."))
        }
        let title = first.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = proposal.source
        guard try store.paper(id: source.paperID).fileHash == source.documentHash else {
            throw PaperDeskError.conflict(L("论文版本已变化。", "The paper version has changed."))
        }
        let link: ReadingGoalLink
        switch proposal.scope {
        case .overall:
            if let motivation = proposal.motivation,
               try store.readingMotivation(paperID: source.paperID) != motivation {
                throw PaperDeskError.conflict(L("阅读动机已更新，请确认新的目标。", "The reading motivation changed. Confirm the new goal."))
            }
            let option = proposal.options[first.optionIndex]
            let rootSource = option.source ?? source
            let goal = ReadingGoalSession(title: title, source: rootSource, motivation: proposal.motivation,
                                          scopeExplanation: scopeExplanation ?? option.reason,
                                          documentEvidence: option.sourceLabel,
                                          completionCriteria: first.completionCriteria ?? option.completion,
                                          evidenceAnchors: option.evidenceAnchors,
                                          referenceOrigin: proposal.referenceOrigin)
            let attachments = source.messageID == nil ? [] : [ReadingGoalAttachment(source: source)]
            try store.saveReadingGoal(goal, activate: true, attachments: attachments,
                consumingFinalTaskDraft: proposal.isFinalTaskDraft,
                consumingProposalID: proposal.isFinalTaskDraft ? nil : proposal.id)
            if proposal.isFinalTaskDraft { readingGoalExcerptGrants.removeValue(forKey: source.paperID) }
            refreshGoalSessions()
            if selectedPaper?.id == source.paperID { refreshGoalDiscussionLinks() }
            link = ReadingGoalLink(goalID: goal.id)
            if proposal.isFinalTaskDraft, selectedPaper?.id == source.paperID { readingMotivation = nil }
        case .subgoal(let parent, _, let question):
            link = try confirmPlannedTasks(proposal, selections: selections, focusedOption: focusedOption,
                                           parent: parent, question: question, allowFocusTransfer: true)
        case .firstLayer(let parent, _):
            link = try confirmPlannedTasks(proposal, selections: selections, focusedOption: focusedOption,
                                           parent: parent, question: nil, allowFocusTransfer: true)
        }
        _ = try finishReadingGoalProposal(record, status: .accepted(link: link, title: title))
        confirmedReadingGoalProposalID = id
        if proposal.isFinalTaskDraft, title == proposal.options.first?.title,
           let subgoals = proposal.initialSubgoals, !subgoals.isEmpty {
            let firstLayer = ReadingGoalProposal(id: "initial-layer-" + link.goalID,
                paperTitle: proposal.paperTitle, clientName: proposal.clientName,
                options: subgoals, source: source, scope: .firstLayer(parent: link, parentTitle: title))
            // Let the sidebar show the saved main goal before offering its optional children.
            Task { [weak self] in _ = try? self?.submitReadingGoalProposal(firstLayer) }
        }
    }

    func cancelReadingGoalProposal(id: String, revision: Int) {
        guard let record = readingGoalProposals[id], record.status == .pending,
              record.proposal.revision == revision, !record.proposal.isFinalTaskDraft,
              record.proposal.scope == .overall || record.proposal.parentLink != nil else { return }
        _ = try? finishReadingGoalProposal(record, status: .cancelled)
    }

    private func finishReadingGoalProposal(_ record: ReadingGoalProposalRecord,
                                           status: ReadingGoalProposalStatus) throws -> ReadingGoalProposalRecord {
        var updated = record
        updated.status = status
        let id = updated.proposal.id
        switch status {
        case .cancelled, .withdrawn:
            try clearPersistedReadingGoalProposal(updated.proposal)
        case .pending, .accepted:
            break
        }
        readingGoalProposals[id] = updated
        if readingGoalReviewRequest?.proposalID == id { readingGoalReviewRequest = nil }
        readingGoalProposalOrder.removeAll { $0 == id }
        return updated
    }

    private func staleReadingGoalProposal() -> PaperDeskError {
        .conflict(L("目标草稿已有新版本或已经处理，请查看当前状态。",
                    "This goal draft has a newer revision or has already been handled. Check its current status."))
    }
}
