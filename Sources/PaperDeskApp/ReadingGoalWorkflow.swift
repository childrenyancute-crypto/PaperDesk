import AppKit
import Foundation
import PaperDeskCore
import UniformTypeIdentifiers

struct ReadingGoalProgress {
    enum Phase: Equatable {
        case noPaper, needsMotivation, needsGeneration, needsConfirmation, inProgress, paused, completed

        var title: String {
            switch self {
            case .noPaper: return L("请选择一篇文献", "Choose a paper")
            case .needsMotivation: return L("待填写动机", "Motivation needed")
            case .needsGeneration: return L("待生成", "Ready to generate")
            case .needsConfirmation: return L("待确认", "Awaiting confirmation")
            case .inProgress: return L("进行中", "In progress")
            case .paused: return L("已暂停", "Paused")
            case .completed: return L("已完成", "Completed")
            }
        }
    }

    let phase: Phase
    var goals: [ReadingGoalSession] = []
    var goal: ReadingGoalSession?
    var currentTask: ReadingGoalTask?
    var draft: ReadingGoalProposal?
    var motivation: String?
    var finalTask: ReadingGoalSession?

    var currentTitle: String? {
        guard phase == .inProgress else { return nil }
        return currentTask?.title ?? goal?.title
    }
}

extension ReadingGoalSession {
    var savedGoalDetails: (explanation: String?, evidence: String?) {
        guard documentEvidence == nil, let scope = scopeExplanation,
              let quoteStart = scope.range(of: "(?m)^PDF [^\\n]+ · ", options: .regularExpression) else {
            return (scopeExplanation, documentEvidence)
        }
        // Earlier builds appended the original quotations to the scope text.
        let explanation = scope[..<quoteStart.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let evidence = String(scope[quoteStart.lowerBound...])
        return (explanation.isEmpty ? nil : explanation, evidence)
    }
}

func formattedGoalExplanation(_ text: String) -> String {
    text.replacingOccurrences(of: "（摘录[ 0-9、，,]+）", with: "", options: .regularExpression)
        .replacingOccurrences(of: "\\s*([②③④⑤⑥⑦⑧⑨⑩])", with: "\n\n$1", options: .regularExpression)
}

func goalEvidenceEntries(_ text: String) -> [String] {
    var entries: [String] = []
    for line in text.split(whereSeparator: \.isNewline) {
        if entries.isEmpty || line.hasPrefix("PDF ") || line.hasPrefix(L("外部背景", "External background"))
            || line == L("有待核实的原文依据", "Some evidence in the paper remains unverified") {
            entries.append(String(line))
        } else {
            entries[entries.count - 1] += " " + line
        }
    }
    return entries
}

extension AppModel {
    var readingGoalProgress: ReadingGoalProgress {
        guard let paper = selectedPaper else { return ReadingGoalProgress(phase: .noPaper) }
        let goals = goalSessions.filter { $0.source.paperID == paper.id }
        let active = activeGoalSession.flatMap { $0.source.paperID == paper.id ? $0 : nil }
        guard let finalTask = goals.first(where: \.isDocumentBasedFinalTask) else {
            let motivation = readingMotivation ?? active?.title ?? goals.first?.title
            if let draft = pendingFinalReadingTask(paperID: paper.id) {
                return ReadingGoalProgress(phase: .needsConfirmation, goals: goals, draft: draft, motivation: motivation)
            }
            let phase: ReadingGoalProgress.Phase = motivation == nil ? .needsMotivation : .needsGeneration
            return ReadingGoalProgress(phase: phase, goals: goals, motivation: motivation)
        }
        if let active, active.completedAt == nil {
            let task = active.tasks.first { $0.id == active.currentTaskID && $0.resolvedAt == nil }
            return ReadingGoalProgress(phase: .inProgress, goals: goals, goal: active, currentTask: task, finalTask: finalTask)
        }
        if finalTask.completedAt == nil {
            return ReadingGoalProgress(phase: .paused, goals: goals, goal: finalTask, finalTask: finalTask)
        }
        return ReadingGoalProgress(phase: .completed, goals: goals, goal: finalTask, finalTask: finalTask)
    }

    var activeGoalLink: ReadingGoalLink? {
        activeGoalSession.map { ReadingGoalLink(goalID: $0.id, taskID: $0.currentTaskID) }
    }

    /// Reads the focus for a specific document, even when the reader is
    /// currently displaying another paper. External turns use this scoped
    /// accessor so a question can never inherit another document's focus.
    func activeGoalLink(for paper: Paper) throws -> ReadingGoalLink? {
        try activeGoal(for: paper).map { ReadingGoalLink(goalID: $0.id, taskID: $0.currentTaskID) }
    }

    private func activeGoal(for paper: Paper) throws -> ReadingGoalSession? {
        guard var goal = try store.activeReadingGoal(paperID: paper.id),
              goal.completedAt == nil,
              goal.source.paperID == paper.id,
              goal.source.documentHash == paper.fileHash else { return nil }
        if let taskID = goal.currentTaskID, !hasLocalOpenTask(taskID, in: goal) {
            goal.currentTaskID = nil
        }
        return goal
    }

    private func hasLocalOpenTask(_ id: String, in goal: ReadingGoalSession) -> Bool {
        goal.tasks.contains { $0.id == id && $0.resolvedAt == nil && $0.source.paperID == goal.source.paperID
            && $0.source.documentHash == goal.source.documentHash }
    }

    func projectCode(for paperID: String) -> String? {
        papers.first { $0.id == paperID }?.projectCode
            ?? (try? store.paper(id: paperID))?.projectCode
    }

    func goalReference(_ link: ReadingGoalLink) -> String? {
        guard let goal = goalSessions.first(where: { $0.id == link.goalID }),
              let number = goal.displayNumber(in: goalSessions, taskID: link.taskID) else { return nil }
        return goalReference(paperID: goal.source.paperID, number: number)
    }

    func goalReference(paperID: String, number: String) -> String {
        projectCode(for: paperID).map { "\($0)-\(number)" } ?? number
    }

    func refreshGoalSessions() {
        do {
            goalSessions = try store.readingGoals()
            // Focus follows the selected document. A goal from another paper
            // remains in history but must not appear as the current task.
            if let paper = selectedPaper {
                activeGoalSession = try activeGoal(for: paper)
            } else {
                activeGoalSession = nil
            }
        } catch { reportGoalError(error) }
    }

    func refreshGoalDiscussionLinks() {
        guard let paper = selectedPaper else {
            goalDiscussionLinks = [:]
            return
        }
        do {
            goalDiscussionLinks = try store.readingGoalLinks(paperID: paper.id)
        } catch {
            goalDiscussionLinks = [:]
            reportGoalError(error)
        }
    }

    @discardableResult
    func createGoalSession(title: String) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let source = currentGoalSource() else { return false }
        return saveGoalChange(ReadingGoalSession(title: title, source: source), activate: true)
    }

    func createGoalSession(title: String, for paper: Paper) throws {
        let state = try store.readingState(paperID: paper.id)
        let source = ReadingGoalSource(paperID: paper.id, documentHash: paper.fileHash, pageIndex: state.pageIndex,
                                       contextID: state.focusedSelection?.context.pageIndex == state.pageIndex
                                           ? state.focusedSelection?.id : nil)
        try store.saveReadingGoal(ReadingGoalSession(title: title, source: source), activate: true)
        refreshGoalSessions()
    }

    func selectGoalSession(_ goal: ReadingGoalSession) {
        guard let paper = selectedPaper,
              let latest = goalSessions.first(where: { $0.id == goal.id }),
              latest.completedAt == nil,
              latest.source.paperID == paper.id,
              latest.source.documentHash == paper.fileHash else { return }
        saveGoalChange(latest, activate: true)
    }

    func selectGoalTask(_ taskID: String?) {
        guard var goal = activeGoalSession else { return }
        if let taskID, !hasLocalOpenTask(taskID, in: goal) { return }
        goal.currentTaskID = taskID
        saveGoalChange(goal)
    }

    func focusGoal(_ link: ReadingGoalLink) {
        guard let paper = selectedPaper,
              var goal = goalSessions.first(where: { $0.id == link.goalID && $0.completedAt == nil }),
              goal.source.paperID == paper.id,
              goal.source.documentHash == paper.fileHash else { return }
        if let taskID = link.taskID, !hasLocalOpenTask(taskID, in: goal) { return }
        goal.currentTaskID = link.taskID
        saveGoalChange(goal, activate: true)
    }

    /// Replaces the prerequisite links for one unresolved task. Links may
    /// point at tasks in any goal of the same paper; storage validates the
    /// references and checks the combined graph for cycles.
    @discardableResult
    func setGoalTaskPrerequisites(_ prerequisiteTaskIDs: [String], for taskID: String,
                                  in goalID: String) -> Bool {
        guard var goal = goalSessions.first(where: { $0.id == goalID }),
              goal.completedAt == nil,
              let index = goal.tasks.firstIndex(where: { $0.id == taskID }) else {
            reportGoalError(PaperDeskError.missing(L("找不到要设置前置目标的子目标。", "The target sub-goal could not be found.")))
            return false
        }
        guard goal.tasks[index].resolvedAt == nil else {
            reportGoalError(PaperDeskError.conflict(L("已理解的子目标保留当时的前置关系。",
                                                    "A completed sub-goal keeps its prerequisite links.")))
            return false
        }
        let ids = prerequisiteTaskIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let siblingTaskIDs = Set(goalSessions
            .filter { $0.source.paperID == goal.source.paperID && $0.source.documentHash == goal.source.documentHash }
            .flatMap { $0.tasks.map(\.id) })
        guard ids.allSatisfy({ !$0.isEmpty }), Set(ids).count == ids.count,
              !ids.contains(taskID), ids.allSatisfy({ siblingTaskIDs.contains($0) }) else {
            reportGoalError(PaperDeskError.invalid(L("前置目标必须是同一篇文献中的其他子目标。",
                                                    "Prerequisites must be other sub-goals in the same paper.")))
            return false
        }
        goal.tasks[index].prerequisiteTaskIDs = ids
        return saveGoalChange(goal)
    }

    @discardableResult
    func toggleGoalTaskPrerequisite(_ prerequisiteTaskID: String, for taskID: String,
                                    in goalID: String) -> Bool {
        guard let goal = goalSessions.first(where: { $0.id == goalID }),
              let task = goal.tasks.first(where: { $0.id == taskID }) else {
            reportGoalError(PaperDeskError.missing(L("找不到阅读目标。", "The reading goal could not be found.")))
            return false
        }
        var prerequisites = task.prerequisiteTaskIDs
        if let index = prerequisites.firstIndex(of: prerequisiteTaskID) {
            prerequisites.remove(at: index)
        } else {
            prerequisites.append(prerequisiteTaskID)
        }
        return setGoalTaskPrerequisites(prerequisites, for: taskID, in: goalID)
    }

    func pauseGoalTracking() {
        do {
            if let paper = selectedPaper {
                try store.clearActiveReadingGoal(paperID: paper.id)
            }
            refreshGoalSessions()
        } catch { reportGoalError(error) }
    }

    func goalLink(for message: PaperChatMessage) -> ReadingGoalLink? {
        goalAnswer(for: message).flatMap { goalDiscussionLinks[$0.id] }
    }

    /// Returns the goal/task that was frozen as the parent for a suggested
    /// child goal when this answer was archived. This deliberately reads the
    /// answer's original snapshot instead of using the currently selected
    /// goal: the user may pause, switch, or complete another goal before
    /// deciding whether to adopt the suggestion.
    func goalSuggestionParent(for message: PaperChatMessage) -> ReadingGoalLink? {
        guard let answer = goalAnswer(for: message),
              answer.goalSuggestion != nil,
              let snapshotID = answer.readingSnapshotID else { return nil }
        return (try? store.readingSnapshot(id: snapshotID))?.goalSuggestionParent
    }

    func goalQuestion(for message: PaperChatMessage) -> String {
        if message.role == .user { return message.text }
        guard let index = discussion.firstIndex(where: { $0.id == message.id }), index > 0 else { return "" }
        let question = discussion[index - 1]
        guard question.role == .user, question.readingSnapshotID == message.readingSnapshotID else { return "" }
        return question.text
    }

    @discardableResult
    func createGoalTask(title: String, from message: PaperChatMessage) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return false }
        do {
            let draft = try goalTaskDraftContext(for: message)
            _ = try addReadingGoalTask(title: title, question: draft.question, source: draft.source,
                                       parent: draft.parent, relationship: draft.answer.goalSuggestion?.rationale)
            return true
        } catch {
            reportGoalError(error)
            return false
        }
    }

    func reviewGoalTask(from message: PaperChatMessage) {
        do {
            let draft = try goalTaskDraftContext(for: message)
            let prefix = "discussion-child-" + draft.answer.id
            if let pending = pendingChildReadingProposals(goalID: draft.parent.goalID)
                .first(where: { $0.id == prefix || $0.id.hasPrefix(prefix + "-") }),
               let paperID = selectedPaper?.id {
                readingGoalReviewRequest = ReadingGoalReviewRequest(paperID: paperID, proposalID: pending.id)
                return
            }
            let id = readingGoalProposals[prefix] == nil ? prefix : prefix + "-" + UUID().uuidString
            let paper = try store.paper(id: draft.source.paperID)
            let title = draft.answer.goalSuggestion?.title ?? String(draft.question.prefix(160))
            let option = ReadingGoalProposalOption(title: title, reason: draft.answer.goalSuggestion?.rationale,
                                                  source: draft.source)
            _ = try submitReadingGoalProposal(ReadingGoalProposal(
                id: id, paperTitle: paper.title, clientName: draft.answer.origin?.clientName,
                options: [option], source: draft.source,
                scope: .subgoal(parent: draft.parent, parentTitle: draft.parentTitle, question: draft.question)))
        } catch {
            reportGoalError(error)
        }
    }

    private func goalTaskDraftContext(for message: PaperChatMessage) throws
        -> (answer: PaperChatMessage, question: String, source: ReadingGoalSource, parent: ReadingGoalLink, parentTitle: String) {
        let question = goalQuestion(for: message)
        guard let answer = goalAnswer(for: message), !question.isEmpty,
              let source = goalSource(for: message, preferCitation: answer.goalSuggestion != nil) else {
            throw PaperDeskError.invalid(L("找不到这轮的提问或出处。", "This answer has no question or source."))
        }
        let parent: ReadingGoalLink
        if let frozenParent = goalSuggestionParent(for: message) {
            parent = frozenParent
        } else {
            let link = goalLink(for: message)
            let linkedGoal = link.flatMap { link in goalSessions.first { $0.id == link.goalID && $0.completedAt == nil } }
            guard let goal = linkedGoal ?? activeGoalSession else {
                throw PaperDeskError.conflict(L("请先选择一个阅读目标。", "Choose a reading goal first."))
            }
            parent = ReadingGoalLink(goalID: goal.id, taskID: linkedGoal == nil ? goal.currentTaskID : link?.taskID)
        }
        guard let goal = goalSessions.first(where: { $0.id == parent.goalID && $0.completedAt == nil }),
              parent.taskID == nil || goal.tasks.contains(where: { $0.id == parent.taskID && $0.resolvedAt == nil }) else {
            throw PaperDeskError.conflict(L("这轮的上级目标已结束或不存在。", "This answer's parent goal has ended or no longer exists."))
        }
        guard goal.source.paperID == source.paperID,
              goal.source.documentHash == source.documentHash else {
            throw PaperDeskError.conflict(L("当前版本暂不把跨文献问答接入新的子目标。请先切换到上级目标所属文献。",
                                            "New sub-goals must stay within the parent document. Open the parent paper first."))
        }
        let task = goal.tasks.first { $0.id == parent.taskID }
        let parentTitle = task.map { goal.title + " › " + $0.title } ?? goal.title
        return (answer, question, source, parent, parentTitle)
    }

    func addReadingGoalTask(title: String, question: String, source: ReadingGoalSource,
                            parent: ReadingGoalLink, relationship: String? = nil,
                            completionCriteria: String? = nil, sourceLabel: String? = nil,
                            archivedAnswerSource: ReadingGoalSource? = nil,
                            existingTaskID: String? = nil) throws -> ReadingGoalLink {
        let draft = ReadingGoalTaskDraft(existingTaskID: existingTaskID, title: title,
                                         question: question, relationship: relationship,
                                         completionCriteria: completionCriteria,
                                         sourceLabel: sourceLabel, source: source,
                                         archivedAnswerSource: archivedAnswerSource)
        // This is the original one-task API. It intentionally restores the
        // frozen parent as the reader focus even when the user switched goals
        // while an external proposal was pending.
        return try addReadingGoalTasks([draft], under: parent,
                                       allowFocusTransfer: true).first!
    }

    /// Adds or updates a group of tasks under the parent captured by an
    /// earlier reading snapshot. Every task and optional archived-answer link
    /// is committed with one goal write, so a partially created task tree
    /// cannot be left behind if validation fails.
    ///
    /// A draft with `existingTaskID` updates that task in place. This is the
    /// stable-ID path for a rephrased question; a draft without it creates a
    /// new child. At most one task can be marked understood by this call.
    @discardableResult
    func addReadingGoalTasks(_ drafts: [ReadingGoalTaskDraft], under parent: ReadingGoalLink,
                             resolvedTaskID: String? = nil, understanding: String? = nil,
                             resolutionSource: ReadingGoalSource? = nil,
                             resolutionMessage: PaperChatMessage? = nil,
                             focusedIndex: Int? = nil, resolvedIndex: Int? = nil,
                             allowFocusTransfer: Bool = false,
                             consumingChildProposalID: String? = nil) throws -> [ReadingGoalLink] {
        guard !drafts.isEmpty else {
            throw PaperDeskError.invalid(L("至少需要一个子目标。", "At least one sub-goal is required."))
        }
        guard var goal = goalSessions.first(where: { $0.id == parent.goalID && $0.completedAt == nil }) else {
            throw PaperDeskError.conflict(L("这个主目标已经结束或不存在。", "This main goal has ended or no longer exists."))
        }
        guard let selectedPaper,
              goal.source.paperID == selectedPaper.id,
              goal.source.documentHash == selectedPaper.fileHash,
              drafts.allSatisfy({ $0.source.paperID == goal.source.paperID &&
                                  $0.source.documentHash == goal.source.documentHash }) else {
            throw PaperDeskError.conflict(L("当前版本暂不把跨文献内容加入新的子目标。请在主目标所属文献中确认。",
                                            "New sub-goals must stay within the parent document. Confirm them from the parent paper."))
        }
        if let parentID = parent.taskID {
            guard let parentTask = goal.tasks.first(where: { $0.id == parentID }) else {
                throw PaperDeskError.missing(L("找不到上一级子目标。", "The parent sub-goal is unavailable."))
            }
            guard parentTask.resolvedAt == nil else {
                throw PaperDeskError.conflict(L("上一级子目标已完成，不能再接收这条建议。",
                                                "The parent sub-goal is already completed."))
            }
        }

        let currentGoalIsFocused = activeGoalSession?.id == goal.id
        let focusWasFrozenParent = currentGoalIsFocused
            && activeGoalSession?.currentTaskID == parent.taskID
        let originalCurrentTaskID = currentGoalIsFocused
            ? (activeGoalSession?.currentTaskID ?? goal.currentTaskID)
            : goal.currentTaskID
        var links: [ReadingGoalLink] = []
        var attachments: [ReadingGoalAttachment] = []
        var seenTaskIDs = Set<String>()

        for draft in drafts {
            let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let question = draft.question.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !question.isEmpty else {
                throw PaperDeskError.invalid(L("子目标标题和问题不能为空。", "A sub-goal needs both a title and a question."))
            }
            let taskID: String
            if let existingID = draft.existingTaskID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !existingID.isEmpty {
                guard !seenTaskIDs.contains(existingID),
                      let index = goal.tasks.firstIndex(where: { $0.id == existingID }) else {
                    throw PaperDeskError.missing(L("找不到要更新的子目标。", "The sub-goal to update is unavailable."))
                }
                guard goal.tasks[index].parentTaskID == parent.taskID else {
                    throw PaperDeskError.conflict(L("要更新的子目标不属于冻结的上一级目标。",
                                                    "The sub-goal to update is not under the frozen parent."))
                }
                guard goal.tasks[index].resolvedAt == nil else {
                    throw PaperDeskError.conflict(L("已经确认的子目标不能被改写。",
                                                    "A completed sub-goal cannot be rephrased."))
                }
                taskID = existingID
                goal.tasks[index].title = title
                goal.tasks[index].question = question
                goal.tasks[index].relationship = draft.relationship
                goal.tasks[index].completionCriteria = draft.completionCriteria
                goal.tasks[index].sourceLabel = draft.sourceLabel
                goal.tasks[index].source = draft.source
                if let evidenceAnchors = draft.evidenceAnchors {
                    goal.tasks[index].evidenceAnchors = evidenceAnchors
                }
                if !draft.prerequisiteTaskIDs.isEmpty {
                    goal.tasks[index].prerequisiteTaskIDs = draft.prerequisiteTaskIDs
                }
            } else {
                let task = ReadingGoalTask(parentTaskID: parent.taskID, title: title,
                                           question: question, relationship: draft.relationship,
                                           prerequisiteTaskIDs: draft.prerequisiteTaskIDs,
                                           completionCriteria: draft.completionCriteria,
                                           sourceLabel: draft.sourceLabel, source: draft.source,
                                           evidenceAnchors: draft.evidenceAnchors)
                taskID = task.id
                goal.tasks.append(task)
            }
            seenTaskIDs.insert(taskID)
            links.append(ReadingGoalLink(goalID: goal.id, taskID: taskID))

            let archivedSource = draft.archivedAnswerSource
                ?? (draft.source.messageID == nil ? nil : draft.source)
            if let archivedSource, archivedSource.messageID != nil {
                attachments.append(ReadingGoalAttachment(source: archivedSource, taskID: taskID))
            }
        }

        var indexedResolvedID: String?
        if let resolvedIndex {
            guard drafts.indices.contains(resolvedIndex), links.indices.contains(resolvedIndex) else {
                throw PaperDeskError.invalid(L("已理解的子目标编号无效。", "The resolved sub-goal index is invalid."))
            }
            indexedResolvedID = links[resolvedIndex].taskID
        }
        let explicitResolvedID = resolvedTaskID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicitResolvedID, let indexedResolvedID, explicitResolvedID != indexedResolvedID {
            throw PaperDeskError.conflict(L("已理解的子目标指向不一致。", "The resolved sub-goal references disagree."))
        }
        let resolvedID = explicitResolvedID?.isEmpty == false ? explicitResolvedID : indexedResolvedID
        let resolvedTaskWasOriginalFocus = currentGoalIsFocused && resolvedID != nil
            && originalCurrentTaskID == resolvedID
        let selectedTaskID = focusedIndex.flatMap { index in
            links.indices.contains(index) ? links[index].taskID : nil
        }
        let resolvedTaskWasSelectedFocus = resolvedID != nil && selectedTaskID == resolvedID
        if let resolvedID, !resolvedID.isEmpty {
            guard goal.tasks.contains(where: { $0.id == resolvedID }) else {
                throw PaperDeskError.missing(L("找不到要确认的子目标。", "The sub-goal to complete is unavailable."))
            }
            let understanding = understanding?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !understanding.isEmpty else {
                throw PaperDeskError.invalid(L("请先写下这项子目标的理解。", "Write an understanding before completing this sub-goal."))
            }
            guard let index = goal.tasks.firstIndex(where: { $0.id == resolvedID }) else { throw PaperDeskError.missing("找不到阅读目标任务") }
            guard goal.tasks[index].resolvedAt == nil else {
                throw PaperDeskError.conflict(L("这个子目标已经确认过了。", "This sub-goal is already completed."))
            }
            goal.tasks[index].resolution = understanding
            goal.tasks[index].resolvedAt = Date()
            goal.tasks[index].resolutionSource = resolutionMessage.flatMap { goalSource(for: $0, preferCitation: true) }
                ?? resolutionSource ?? goal.tasks[index].source
        } else if understanding != nil {
            throw PaperDeskError.invalid(L("需要同时指定要确认的子目标。", "Specify which sub-goal the understanding belongs to."))
        }

        if resolvedTaskWasOriginalFocus {
            let parentID = goal.tasks.first(where: { $0.id == resolvedID })?.parentTaskID
            goal.currentTaskID = parentID.flatMap { parent in
                goal.tasks.first(where: { $0.id == parent && $0.resolvedAt == nil })?.id
            }
        } else if focusWasFrozenParent || allowFocusTransfer {
            if resolvedTaskWasSelectedFocus, let resolvedID {
                let parentID = goal.tasks.first(where: { $0.id == resolvedID })?.parentTaskID
                goal.currentTaskID = parentID.flatMap { parent in
                    goal.tasks.first(where: { $0.id == parent && $0.resolvedAt == nil })?.id
                }
            } else if let focusedIndex, focusedIndex >= 0 {
                guard links.indices.contains(focusedIndex) else {
                    throw PaperDeskError.invalid(L("当前子目标编号无效。", "The focused sub-goal index is invalid."))
                }
                goal.currentTaskID = links[focusedIndex].taskID
            } else if focusedIndex == -1 {
                // Explicitly preserve the task selected when the event was
                // accepted. This is important when the user switched focus
                // while an external planner was still working.
                goal.currentTaskID = originalCurrentTaskID
            } else if let resolvedID, !resolvedID.isEmpty {
                goal.currentTaskID = goal.tasks.first(where: { $0.resolvedAt == nil })?.id
            } else if let last = links.last?.taskID {
                goal.currentTaskID = last
            }
        } else {
            // The frozen parent belongs to an older goal focus (or the user
            // switched tasks since the event). Keep the current selection and
            // never steal focus just because this transaction adds a task.
            goal.currentTaskID = originalCurrentTaskID
        }

        try store.saveReadingGoal(goal, activate: (currentGoalIsFocused || allowFocusTransfer),
                                  attachingSources: attachments, consumingProposalID: consumingChildProposalID)
        refreshGoalSessions()
        let sourcePaperIDs = Set(drafts.map { $0.source.paperID } + attachments.map { $0.source.paperID })
        if sourcePaperIDs.contains(selectedPaper.id) { refreshGoalDiscussionLinks() }
        return links
    }

    @discardableResult
    func attachGoalDiscussion(_ message: PaperChatMessage, to link: ReadingGoalLink?) -> Bool {
        guard let paper = selectedPaper, let answer = goalAnswer(for: message) else { return false }
        if let link,
           let goal = goalSessions.first(where: { $0.id == link.goalID }),
           (goal.source.paperID != paper.id || goal.source.documentHash != paper.fileHash
            || link.taskID.map { taskID in
                !goal.tasks.contains { $0.id == taskID && $0.source.paperID == paper.id
                    && $0.source.documentHash == paper.fileHash }
            } == true) {
            reportGoalError(PaperDeskError.conflict(L("当前版本不把讨论挂到另一篇文献的进行中目标。",
                                                    "A discussion cannot be attached to an active goal from another paper.")))
            return false
        }
        do {
            try store.setReadingGoalLink(link, paperID: paper.id, messageID: answer.id)
            refreshGoalDiscussionLinks()
            return true
        } catch {
            reportGoalError(error)
            return false
        }
    }

    @discardableResult
    func resolveGoalTask(_ taskID: String, understanding: String, from message: PaperChatMessage? = nil) -> Bool {
        let understanding = understanding.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !understanding.isEmpty, var goal = activeGoalSession,
              let index = goal.tasks.firstIndex(where: { $0.id == taskID && $0.resolvedAt == nil }) else { return false }
        do {
            let link = ReadingGoalLink(goalID: goal.id, taskID: taskID)
            let archivedSources = try store.readingGoalSources(goalID: goal.id)
            let latestSource = try archivedSources.last { source in
                guard let messageID = source.messageID else { return false }
                return try store.readingGoalLink(paperID: source.paperID, messageID: messageID) == link
            }
            goal.tasks[index].resolution = understanding
            goal.tasks[index].resolvedAt = Date()
            goal.tasks[index].resolutionSource = message.flatMap { goalSource(for: $0, preferCitation: true) }
                ?? latestSource ?? currentGoalSource()
            if goal.currentTaskID == taskID {
                let parentID = goal.tasks[index].parentTaskID
                goal.currentTaskID = goal.tasks.first(where: { $0.id == parentID && $0.resolvedAt == nil })?.id
            }
            return saveGoalChange(goal)
        } catch {
            reportGoalError(error)
            return false
        }
    }

    @discardableResult
    func completeGoalSession(understanding: String) -> Bool {
        let understanding = understanding.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !understanding.isEmpty, var goal = activeGoalSession else { return false }
        goal.currentTaskID = nil
        goal.completedAt = Date()
        goal.finalRecord = goalRecord(for: goal, understanding: understanding)
        return saveGoalChange(goal)
    }

    func openGoalSource(_ source: ReadingGoalSource) {
        do {
            let paper = try store.paper(id: source.paperID)
            guard paper.fileHash == source.documentHash else {
                throw PaperDeskError.conflict(L("这条记录的 PDF 版本已更换。", "The PDF for this record has changed."))
            }
            if selectedPaper?.id != paper.id { openPaper(paper) }
            guard selectedPaper?.id == paper.id else { return }
            if let contextID = source.contextID, let context = try store.context(id: contextID),
               context.paperID == paper.id, context.documentHash == paper.fileHash {
                showSelection(context)
            } else {
                navigate(pageIndex: source.pageIndex)
            }
            if let messageID = source.messageID, let answer = discussion.first(where: { $0.id == messageID }) {
                if let conversationID = answer.conversationID {
                    activeReadingConversationID = "conversation:" + conversationID
                }
                goalDiscussionNavigationID = messageID
            }
        } catch { reportGoalError(error) }
    }

    func goalSources(for goal: ReadingGoalSession) -> [ReadingGoalSource] {
        (try? store.readingGoalSources(goalID: goal.id)) ?? []
    }

    func goalSourceLabel(_ source: ReadingGoalSource) -> String {
        let title = papers.first(where: { $0.id == source.paperID })?.title ?? L("文献", "Paper")
        return L("\(title) · 第 \(source.pageIndex + 1) 页", "\(title) · Page \(source.pageIndex + 1)")
    }

    func exportGoalRecord(_ goal: ReadingGoalSession) {
        guard let record = goal.finalRecord else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = L("目标阅读记录.md", "Goal reading record.md")
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try record.write(to: url, atomically: true, encoding: .utf8)
            statusMessage = L("结项记录已导出。", "Goal record exported.")
        } catch { reportGoalError(error) }
    }

    private func goalAnswer(for message: PaperChatMessage) -> PaperChatMessage? {
        if message.role == .assistant { return message }
        guard let index = discussion.firstIndex(where: { $0.id == message.id }),
              discussion.indices.contains(index + 1) else { return nil }
        let answer = discussion[index + 1]
        guard answer.role == .assistant, answer.readingSnapshotID == message.readingSnapshotID else { return nil }
        return answer
    }

    private func currentGoalSource() -> ReadingGoalSource? {
        guard let paper = selectedPaper else { return nil }
        return ReadingGoalSource(paperID: paper.id, documentHash: paper.fileHash, pageIndex: currentPageIndex,
                                 contextID: context?.pageIndex == currentPageIndex ? context?.id : nil)
    }

    private func goalSource(for message: PaperChatMessage, preferCitation: Bool) -> ReadingGoalSource? {
        guard let paper = selectedPaper, let answer = goalAnswer(for: message) else { return nil }
        let snapshot = answer.readingSnapshotID.flatMap { try? store.readingSnapshot(id: $0) }
        let contextID = (preferCitation ? answer.citations?.first?.contextID : nil)
            ?? snapshot?.state.focusedSelection?.id ?? answer.sourceContextIDs?.first ?? answer.contextID
        let anchor = contextID.flatMap { try? store.context(id: $0) }
        let pageIndex = anchor?.pageIndex ?? snapshot?.state.pageIndex ?? answer.sourcePageIndex ?? currentPageIndex
        return ReadingGoalSource(paperID: paper.id, documentHash: snapshot?.state.documentHash ?? paper.fileHash,
                                 pageIndex: pageIndex, contextID: anchor?.id, messageID: answer.id)
    }

    @discardableResult
    private func saveGoalChange(_ goal: ReadingGoalSession, activate: Bool = false) -> Bool {
        do {
            try store.saveReadingGoal(goal, activate: activate)
            refreshGoalSessions()
            return true
        } catch {
            reportGoalError(error)
            return false
        }
    }

    private func goalRecord(for goal: ReadingGoalSession, understanding: String) -> String {
        var sections = [L("# 目标阅读记录", "# Goal reading record")]
        if let motivation = goal.motivation, !motivation.isEmpty {
            sections.append(L("## 最初的阅读动机", "## Original motivation"))
            sections.append(motivation)
        }
        let numbers = goal.displayNumbers(in: goalSessions)
        func reference(_ number: String?) -> String? {
            number.map { goalReference(paperID: goal.source.paperID, number: $0) }
        }
        let rootTitle = [reference(numbers?.root), goal.title].compactMap { $0 }.joined(separator: " ")
        sections.append("## " + rootTitle)
        let details = goal.savedGoalDetails
        if let explanation = details.explanation {
            sections.append(L("### 目标说明", "### Goal details") + "\n\n" + explanation)
        }
        if let evidence = details.evidence {
            sections.append(L("### 文献依据", "### Evidence in the paper") + "\n\n" + evidence)
        }
        if let completion = goal.completionCriteria {
            sections.append(L("### 完成标准", "### Completion criteria") + "\n\n" + completion)
        }
        sections.append(goalSourceLabel(goal.source))

        if !goal.tasks.isEmpty {
            sections.append(L("## 子目标和解决过程", "## Sub-goals and progress"))
            var children: [String: [ReadingGoalTask]] = [:]
            var roots: [ReadingGoalTask] = []
            for task in goal.tasks {
                if let parentID = task.parentTaskID {
                    children[parentID, default: []].append(task)
                } else {
                    roots.append(task)
                }
            }
            var renderedIDs = Set<String>()
            func appendTask(_ task: ReadingGoalTask, depth: Int) {
                guard renderedIDs.insert(task.id).inserted else { return }
                let indent = String(repeating: "  ", count: depth)
                let status = task.resolvedAt == nil ? "○" : "✓"
                let title = [reference(numbers?.children[task.id]), task.title].compactMap { $0 }.joined(separator: " ")
                var heading = "\(indent)- \(status) \(title)"
                if let relationship = task.relationship, !relationship.isEmpty {
                    heading += L("（关系：\(relationship)）", " (\(relationship))")
                }
                sections.append(heading)
                sections.append("\(indent)  " + task.question + "\n\n\(indent)  " + goalSourceLabel(task.source))
                if let sourceLabel = task.sourceLabel, !sourceLabel.isEmpty {
                    sections.append("\(indent)  " + L("文献依据", "Evidence in the paper") + "\n\n\(indent)  " + sourceLabel)
                }
                if let criteria = task.completionCriteria, !criteria.isEmpty {
                    sections.append("\(indent)  " + L("完成标准：\(criteria)", "Completion criteria: \(criteria)"))
                }
                if let resolution = task.resolution {
                    sections.append("\(indent)  " + resolution)
                    if let source = task.resolutionSource, source != task.source {
                        sections.append("\(indent)  " + L("解决依据 · ", "Resolution source · ") + goalSourceLabel(source))
                    }
                }
                for child in children[task.id] ?? [] { appendTask(child, depth: depth + 1) }
            }
            for root in roots { appendTask(root, depth: 0) }
            // A malformed imported history should not make a report silently
            // omit tasks that are not reachable from a root.
            if renderedIDs.count < goal.tasks.count {
                for task in goal.tasks where !renderedIDs.contains(task.id) {
                    appendTask(task, depth: 0)
                }
            }
        }

        sections.append(L("## 最终理解", "## What I understand now"))
        sections.append(understanding)
        let openTasks = goal.tasks.filter { $0.resolvedAt == nil }
        if !openTasks.isEmpty {
            sections.append(L("## 留待继续的问题", "## Open questions"))
            sections.append(openTasks.map {
                let title = [reference(numbers?.children[$0.id]), $0.title].compactMap { $0 }.joined(separator: " ")
                return "- " + title + " · " + goalSourceLabel($0.source)
            }.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    private func reportGoalError(_ error: Error) {
        errorMessage = error.localizedDescription
        statusMessage = nil
    }
}
