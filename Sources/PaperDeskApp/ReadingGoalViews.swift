import SwiftUI
import AppKit
import PaperDeskCore

private final class ReadingGoalTaskResolutionState: ObservableObject {
    @Published var understanding = ""
}

final class ReadingGoalDiscussionState: ObservableObject {
    @Published var resolvingTask: ReadingGoalTask?
    var resolutionMessage: PaperChatMessage?
}

private enum ReadingGoalDisplayMode: Hashable {
    case outline
    case graph
}

private enum ReadingGoalRoute: Equatable {
    case list
    case pending(String)
    case goal(String)
    /// The main goal has not been set up yet. It still appears as a normal
    /// list entry; this route shows its unfilled detail.
    case unconfirmed
}

private struct PendingChildSelection: Equatable {
    let proposalID: String
    let optionIndex: Int

    var nodeID: String { "pending-\(proposalID)-\(optionIndex)" }
}

@MainActor
private final class ReadingGoalPanelState: ObservableObject {
    @Published var route: ReadingGoalRoute = .list
    @Published var displayMode: ReadingGoalDisplayMode = .outline
    @Published var selectedLink: ReadingGoalLink?
    @Published var selectedPendingChild: PendingChildSelection?
    @Published var showingMotivation = false
    @Published var showingAdditionalGoal = false
    @Published var completingGoal: ReadingGoalSession?
    @Published var resolvingGoal: ReadingGoalTask?

    @Published var motivationDraft = ""
    @Published var motivationError: String?
    @Published var newGoalDraft = ""
    @Published var newGoalError: String?
    @Published var completionDraft = ""
    @Published var resolutionDraft = ""
    // A proposal can be revised by an external harness while this view is
    // open, so the proposal ID/revision below are used to decide when it is
    // safe to replace the selected candidate.
    @Published var pendingGoalID: String?
    @Published var pendingGoalRevision: Int?
    @Published var pendingGoalOptionIndex = 0
    @Published var pendingGoalError: String?
    @Published var collapsedOutlineTaskIDs: Set<String> = []
    @Published var graphShowsFullGraph = false
    @Published var graphLocationRequest = 0
    @Published var crossPaperExcerptTarget: Paper?
}

/// Inline goals panel for the reader inspector: outline, detail, and the
/// add/complete/resolve forms that used to live in separate sheets.
struct ReadingGoalPanel: View {
    @ObservedObject var model: AppModel
    var onOpenSource: ((ReadingGoalSource) -> Void)? = nil
    var statusSelection: Binding<ReadingGoalLink?> = .constant(nil)

    @StateObject private var form = ReadingGoalPanelState()

    private var progress: ReadingGoalProgress { model.readingGoalProgress }

    /// Overall proposals include both the durable paper-grounded draft and
    /// older MCP-created proposals.  Keeping the list here means the panel
    /// can render whichever proposal the external client asked us to review,
    /// instead of routing every proposal through the legacy floating window.
    private var pendingOverallDrafts: [ReadingGoalProposal] {
        guard let paperID = model.selectedPaper?.id else { return [] }
        return model.pendingOverallReadingProposals(paperID: paperID)
    }

    private var pendingDraftIdentity: [String] {
        pendingOverallDrafts.map { "\($0.id):\($0.revision)" }
    }

    private func pendingDraft(id: String) -> ReadingGoalProposal? {
        pendingOverallDrafts.first(where: { $0.id == id })
    }

    private var localGoals: [ReadingGoalSession] {
        progress.goals.sorted {
            if $0.isDocumentBasedFinalTask != $1.isDocumentBasedFinalTask { return $0.isDocumentBasedFinalTask }
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
    }

    private var childDraftIdentity: [String] {
        guard case .goal(let goalID) = form.route else { return [] }
        return model.pendingChildReadingProposals(goalID: goalID).map { "\($0.id):\($0.revision)" }
    }

    private var selectedChildDraft: ReadingGoalProposal? {
        guard let selected = form.selectedPendingChild, case .goal(let goalID) = form.route else { return nil }
        return model.pendingChildReadingProposals(goalID: goalID).first { $0.id == selected.proposalID }
    }

    private var shownLink: ReadingGoalLink? {
        if let selected = form.selectedLink, goal(for: selected) != nil { return selected }
        if case .goal(let id) = form.route, let goal = goalByID(id) {
            if let link = model.activeGoalLink, link.goalID == id { return link }
            return ReadingGoalLink(goalID: goal.id)
        }
        guard let main = progress.finalTask else { return nil }
        if let link = model.activeGoalLink, localGoals.contains(where: { $0.id == link.goalID }) { return link }
        return ReadingGoalLink(goalID: main.id)
    }

    private func goalByID(_ id: String) -> ReadingGoalSession? {
        model.goalSessions.first(where: { $0.id == id })
    }

    var body: some View {
        Group {
            if let paper = model.selectedPaper {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let code = paper.projectCode {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(code).font(InspectorText.labelStrong.monospacedDigit()).foregroundStyle(ReaderPalette.action)
                                Text(paper.effectiveProjectName).font(InspectorText.label).lineLimit(1)
                            }
                        }
                        switch form.route {
                        case .list:
                            goalList
                        case .pending(let proposalID):
                            pendingView(proposalID: proposalID)
                        case .goal(let id):
                            if let goal = goalByID(id) {
                                treeView(goal)
                            } else {
                                goalList
                            }
                        case .unconfirmed:
                            if progress.finalTask == nil && pendingOverallDrafts.isEmpty
                                && localGoals.isEmpty {
                                unconfirmedView
                            } else {
                                goalList
                            }
                        }
                    }
                    .padding(12)
                }
            } else {
                ContentUnavailableView(L("请选择一篇文献", "Choose a paper"), systemImage: "doc.text")
            }
        }
        .font(InspectorText.body)
        .background(ReaderPalette.inspector)
        .onChange(of: model.selectedPaper?.id) { _, _ in
            form.crossPaperExcerptTarget = nil
            form.selectedLink = nil
            form.selectedPendingChild = nil
            form.route = pendingOverallDrafts.first.map { .pending($0.id) } ?? .list
            form.collapsedOutlineTaskIDs.removeAll()
            form.graphShowsFullGraph = false
            syncPendingDraftIfNeeded(force: true)
        }
        .onChange(of: model.activeGoalLink) { prior, _ in
            if form.selectedPendingChild == nil, form.selectedLink == prior { form.selectedLink = nil }
        }
        .onChange(of: pendingDraftIdentity) { _, _ in
            syncPendingDraftIfNeeded()
        }
        .onChange(of: childDraftIdentity) { _, _ in
            guard let selection = form.selectedPendingChild else { return }
            if let draft = selectedChildDraft {
                if !draft.options.indices.contains(selection.optionIndex) { selectChildDraft(draft, optionIndex: 0) }
            } else {
                finishChildReview(id: selection.proposalID)
            }
        }
        .sheet(item: $form.crossPaperExcerptTarget) { target in
            CrossPaperGoalExcerptPicker(model: model, target: target)
        }
        .onChange(of: model.readingGoalReviewRequest) { _, _ in
            _ = showRequestedDraft()
        }
        .onChange(of: statusSelection.wrappedValue) { _, _ in
            _ = showStatusGoal()
        }
        .onAppear {
            if !showStatusGoal(), !showRequestedDraft() { syncPendingDraftIfNeeded(initial: true) }
        }
    }

    private func showStatusGoal() -> Bool {
        guard let link = statusSelection.wrappedValue else { return false }
        selectLink(link)
        statusSelection.wrappedValue = nil
        return true
    }

    @ViewBuilder
    private var inlineForms: some View {
        if form.showingAdditionalGoal {
            additionalGoalForm
        }
        if form.showingMotivation {
            motivationForm
        }
        if let goal = form.completingGoal {
            completionForm(goal)
        }
        if let task = form.resolvingGoal {
            resolutionForm(task)
        }
    }

    private var additionalGoalForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("添加新的主目标", "Add a main goal")).font(InspectorText.section)
            TextField(L("用一句话写下你想弄清什么", "What do you want to understand?"),
                      text: $form.newGoalDraft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...4)
            if let error = form.newGoalError { formError(error) }
            HStack {
                Spacer()
                Button(L("取消", "Cancel")) { cancelAdditionalGoal() }
                Button(L("添加", "Add")) {
                    guard model.createGoalSession(title: form.newGoalDraft) else {
                        form.newGoalError = model.errorMessage ?? L("暂时无法添加这个目标。")
                        return
                    }
                    cancelAdditionalGoal()
                }
                .buttonStyle(.borderedProminent)
                .disabled(form.newGoalDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
    }

    private var motivationForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("阅读动机", "Motivation")).font(InspectorText.section)
                Spacer()
                Button(L("取消", "Cancel")) { cancelMotivation() }
                    .controlSize(.small)
            }
            if model.hasPendingFinalReadingTask {
                Label(L("主目标待确认，动机暂不可改。", "Motivation is locked until the main goal is confirmed."),
                      systemImage: "lock")
                    .font(InspectorText.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextEditor(text: $form.motivationDraft)
                .font(InspectorText.editable)
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 120, maxHeight: 220)
                .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
            if let error = form.motivationError { formError(error) }
            HStack {
                Spacer()
                Button(L("保存", "Save")) {
                    guard model.saveReadingMotivation(form.motivationDraft) else {
                        form.motivationError = model.readingGoalPlanningError
                            ?? L("阅读动机保存失败。", "The reading motivation could not be saved.")
                        return
                    }
                    cancelMotivation()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.hasPendingFinalReadingTask
                          || form.motivationDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
    }

    private func completionForm(_ goal: ReadingGoalSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("完成阅读目标", "Complete reading goal")).font(InspectorText.section)
                Spacer()
                Button(L("取消", "Cancel")) { cancelCompletion() }
                    .controlSize(.small)
            }
            Text(goal.title)
                .font(InspectorText.label)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("写下你现在能独立说明的内容。",
                   "Write what you can now explain independently."))
                .font(InspectorText.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $form.completionDraft)
                .font(InspectorText.editable)
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 130, maxHeight: 240)
                .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
            HStack {
                Spacer(minLength: 8)
                Button(L("保存结项记录", "Save completion record")) {
                    guard !form.completionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    if model.completeGoalSession(understanding: form.completionDraft) { cancelCompletion() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(form.completionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
    }

    private func resolutionForm(_ task: ReadingGoalTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("确认这个子目标", "Confirm this sub-goal")).font(InspectorText.section)
                Spacer()
                Button(L("取消", "Cancel")) { cancelResolution() }
                    .controlSize(.small)
            }
            Text(task.title)
                .font(InspectorText.label)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("写下你的理解。", "Write what you understand."))
                .font(InspectorText.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $form.resolutionDraft)
                .font(InspectorText.editable)
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 120, maxHeight: 220)
                .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
            HStack {
                Button(L("回到出处", "Open source")) { model.openGoalSource(task.source) }
                    .buttonStyle(.link)
                Spacer()
                Button(L("确认已理解", "Confirm understanding")) {
                    guard !form.resolutionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    if model.resolveGoalTask(task.id, understanding: form.resolutionDraft) { cancelResolution() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(form.resolutionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
    }

    private func formError(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(InspectorText.detail)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func beginAdditionalGoal() {
        form.newGoalDraft = ""
        form.newGoalError = nil
        form.showingAdditionalGoal = true
    }

    private func cancelAdditionalGoal() {
        form.showingAdditionalGoal = false
        form.newGoalDraft = ""
        form.newGoalError = nil
    }

    private func beginMotivation() {
        form.motivationDraft = progress.motivation ?? ""
        form.motivationError = nil
        form.showingMotivation = true
    }

    private func cancelMotivation() {
        form.showingMotivation = false
        form.motivationError = nil
    }

    private func beginCompletion(_ goal: ReadingGoalSession) {
        form.completionDraft = goal.finalRecord ?? ""
        form.completingGoal = goal
    }

    private func cancelCompletion() {
        form.completingGoal = nil
        form.completionDraft = ""
    }

    private func beginResolution(_ task: ReadingGoalTask) {
        form.resolutionDraft = task.resolution ?? ""
        form.resolvingGoal = task
    }

    private func cancelResolution() {
        form.resolvingGoal = nil
        form.resolutionDraft = ""
    }

    private var goalList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(pendingOverallDrafts, id: \.id) { draft in
                Button {
                    form.selectedLink = nil
                    form.selectedPendingChild = nil
                    form.route = .pending(draft.id)
                    syncPendingDraft(draft, force: true)
                } label: {
                    goalCard(title: draft.options.first?.title ?? L("待确认的主目标", "Pending main goal"),
                             number: draft.isFinalTaskDraft ? "1" : nil,
                             status: L("待确认", "Awaiting confirmation"), progress: nil,
                             completed: false, current: false, symbol: "clock")
                }
                .buttonStyle(.plain)
            }
            ForEach(localGoals) { goal in
                Button {
                    form.selectedLink = nil
                    form.selectedPendingChild = nil
                    form.route = .goal(goal.id)
                } label: {
                    goalCard(for: goal)
                }
                .buttonStyle(.plain)
            }
            if progress.finalTask == nil && pendingOverallDrafts.isEmpty && localGoals.isEmpty {
                Button {
                    form.selectedLink = nil
                    form.route = .unconfirmed
                } label: {
                    goalCard(title: progress.draft?.options.first?.title ?? L("主目标", "Main goal"),
                             number: "1", status: progress.phase.title, progress: nil,
                             completed: false, current: false, symbol: "circle.dashed")
                }
                .buttonStyle(.plain)
            }
            inlineForms
            if progress.finalTask != nil {
                Button { beginAdditionalGoal() } label: {
                    Label(L("添加新的主目标", "Add a main goal"), systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
    }

    private func goalCard(for goal: ReadingGoalSession) -> some View {
        let numbers = goal.displayNumbers(in: model.goalSessions)
        let resolved = goal.tasks.filter { $0.resolvedAt != nil }.count
        let isCurrent = goal.completedAt == nil && model.activeGoalLink?.goalID == goal.id
        let status: String = goal.completedAt != nil ? L("已完成", "Completed")
            : isCurrent ? L("进行中", "In progress") : L("未推进", "Not started")
        let reference = numbers.map { displayReference(for: ReadingGoalLink(goalID: goal.id), number: $0.root,
                                                       fullForOtherPaper: goal.source.paperID != model.selectedPaper?.id) }
        return goalCard(title: goal.title, number: reference, status: status,
                        progress: goal.tasks.isEmpty ? nil : "\(resolved)/\(goal.tasks.count)",
                        pendingCount: model.pendingChildReadingProposals(goalID: goal.id).flatMap(\.options).count,
                        completed: goal.completedAt != nil, current: isCurrent,
                        symbol: goal.completedAt != nil ? "checkmark.circle.fill"
                            : isCurrent ? "target" : "circle.dashed")
    }

    private func goalCard(title: String, number: String?, status: String, progress: String?,
                          pendingCount: Int = 0, completed: Bool, current: Bool, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol)
                .foregroundStyle(completed ? ReaderPalette.ready
                                 : current ? ReaderPalette.action : Color.secondary)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let number {
                        Text("#\(number)")
                            .font(InspectorText.labelStrong.monospacedDigit())
                            .foregroundStyle(ReaderPalette.action)
                    }
                    Text(title)
                        .font(InspectorText.labelStrong)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    Text(status)
                    if let progress {
                        Text(L("\(progress) 个子目标", "\(progress) sub-goals"))
                    }
                    if pendingCount > 0 {
                        Text(L("\(pendingCount) 项待确认", "\(pendingCount) pending"))
                    }
                }
                .font(InspectorText.detail)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func pendingView(proposalID: String) -> some View {
        if let draft = pendingDraft(id: proposalID) {
            VStack(alignment: .leading, spacing: 14) {
                backButton
                planningStatus
                inlineForms
                pendingDraftDetail(draft)
            }
            .onAppear { syncPendingDraft(draft) }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                backButton
                Text(L("这条待确认的主目标已经更新或处理。", "This pending main goal was updated or handled."))
                    .font(InspectorText.detail)
                    .foregroundStyle(.secondary)
                if let first = pendingOverallDrafts.first {
                    Button(L("查看当前草案", "Review current draft")) {
                        form.route = .pending(first.id)
                        syncPendingDraft(first, force: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func treeView(_ goal: ReadingGoalSession) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            backButton
            inlineForms
            if let link = shownLink { goalBreadcrumb(for: link, in: goal) }
            singleTreeOutline(goal)
            Divider()
            detail
        }
    }

    @discardableResult
    private func showRequestedDraft() -> Bool {
        guard let request = model.readingGoalReviewRequest, request.paperID == model.selectedPaper?.id else { return false }
        if let draft = pendingDraft(id: request.proposalID) {
            form.selectedPendingChild = nil
            form.route = .pending(draft.id)
            syncPendingDraft(draft, force: true)
        } else if let draft = model.readingGoalProposals[request.proposalID]?.proposal,
                  let parent = draft.parentLink,
                  model.pendingChildReadingProposals(goalID: parent.goalID).contains(where: { $0.id == draft.id }) {
            selectChildDraft(draft, optionIndex: 0)
        } else {
            return false
        }
        // The reader observes the same request to open the Goals tab.
        DispatchQueue.main.async {
            if model.readingGoalReviewRequest == request { model.readingGoalReviewRequest = nil }
        }
        return true
    }

    private func selectChildDraft(_ draft: ReadingGoalProposal, optionIndex: Int) {
        guard let parent = draft.parentLink, goal(for: parent) != nil,
              draft.options.indices.contains(optionIndex) else { return }
        selectLink(parent)
        form.collapsedOutlineTaskIDs.remove(parent.taskID ?? parent.goalID)
        form.selectedPendingChild = PendingChildSelection(proposalID: draft.id, optionIndex: optionIndex)
    }

    private func finishChildReview(id: String) {
        guard form.selectedPendingChild?.proposalID == id else { return }
        form.selectedPendingChild = nil
        guard let record = model.readingGoalProposals[id] else { return }
        if case .accepted(let link, _) = record.status {
            selectLink(link)
        } else if let parent = record.proposal.parentLink {
            selectLink(parent)
        }
    }

    /// Detail for a project whose main goal has not been set up yet. Reached
    /// from the ordinary main-goal row in the list, so the empty project still
    /// reads as a single goal entry rather than a detached block.
    private var unconfirmedView: some View {
        VStack(alignment: .leading, spacing: 14) {
            backButton
            unconfirmedDetail
            planningStatus
        }
    }

    @ViewBuilder
    private func pendingDraftDetail(_ draft: ReadingGoalProposal) -> some View {
        let option = draft.options.indices.contains(form.pendingGoalOptionIndex)
            ? draft.options[form.pendingGoalOptionIndex] : draft.options.first
        VStack(alignment: .leading, spacing: 12) {
            section(L("动机", "Motivation"), draft.motivation)
            if let option {
                goalHeading(number: draft.isFinalTaskDraft ? "1" : nil,
                            title: option.title,
                            status: L("待确认", "Awaiting confirmation"),
                            reference: draft.isFinalTaskDraft ? pendingGoalReference : nil)
                if draft.options.count > 1 {
                    pendingCandidateList(draft)
                }
                pendingGoalContent(option: option)
                if let answer = draft.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty {
                    section(L("相关上下文", "Related context"), answer)
                }
                let source = option.source ?? draft.source
                goalDetails(explanation: option.reason, evidence: option.sourceLabel,
                            anchors: option.evidenceAnchors, at: source,
                            sourceTitle: L("查看原文", "View source"),
                            referenceOrigin: draft.referenceOrigin)
                if draft.isFinalTaskDraft, let target = model.selectedPaper, !model.hasConfirmedReadingTaskForSelectedPaper {
                    crossPaperExcerptsSection(target: target)
                    Button(L("重新生成主目标", "Regenerate main goal"), systemImage: "arrow.clockwise") {
                        model.regenerateFinalReadingTask()
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.readingGoalPlanning)
                }
            } else {
                Text(L("这个草案没有可确认的目标。", "This draft has no confirmable goal."))
                    .font(InspectorText.detail)
                    .foregroundStyle(.secondary)
            }

            if let error = form.pendingGoalError {
                formError(error)
            }

            Button {
                confirmPendingDraft(draft)
            } label: {
                Text(L("确认", "Confirm"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(option == nil
                      || option?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
                      || model.readingGoalPlanning)
        }
        .padding(10)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
    }

    /// Shows the explicitly attached excerpts that the next main-goal
    /// generation may use. These grants are session-scoped and remain
    /// separate from the selected paper's normal reading scope.
    private func crossPaperExcerptsSection(target: Paper) -> some View {
        let excerpts = model.goalExcerptGrants(for: target)
        return VStack(alignment: .leading, spacing: 7) {
            if !excerpts.isEmpty {
                Text(L("附加摘录", "Attached excerpts"))
                    .font(InspectorText.section)
            }
            ForEach(excerpts) { excerpt in
                let sourceTitle = [excerpt.sourcePaper.projectCode,
                                   excerpt.sourcePaper.title].compactMap { $0 }.joined(separator: " · ")
                HStack(alignment: .top, spacing: 8) {
                    DisclosureGroup {
                        Text(excerpt.text)
                            .font(InspectorText.detail)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 5)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sourceTitle)
                                .font(InspectorText.labelStrong)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(L("PDF 第 \(excerpt.pageDescription) 页 · 选区 \(excerpt.selection.label)",
                                   "PDF page \(excerpt.pageDescription) · selection \(excerpt.selection.label)"))
                                .font(InspectorText.detail)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        model.removeGoalExcerpt(id: excerpt.id, from: target)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(L("移除摘录", "Remove excerpt"))
                    .accessibilityLabel(L("移除 \(sourceTitle) 的选区 \(excerpt.selection.label)",
                                          "Remove selection \(excerpt.selection.label) from \(sourceTitle)"))
                }
                .padding(8)
                .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).stroke(ReaderPalette.divider, lineWidth: 0.5) }
            }
            Button {
                form.crossPaperExcerptTarget = target
            } label: {
                Label(L("附上其他文献摘录", "Attach another paper excerpt"), systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(model.readingGoalPlanning)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pendingCandidateList(_ draft: ReadingGoalProposal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("候选目标", "Candidate goals"))
                .font(InspectorText.section)
            ForEach(Array(draft.options.prefix(3).enumerated()), id: \.offset) { index, option in
                Button {
                    selectPendingOption(draft, index: index)
                } label: {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: form.pendingGoalOptionIndex == index
                              ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(form.pendingGoalOptionIndex == index
                                             ? ReaderPalette.action : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(option.title)
                                .font(InspectorText.labelStrong)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(form.pendingGoalOptionIndex == index
                                ? ReaderPalette.softAction : ReaderPalette.surface,
                                in: RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(form.pendingGoalOptionIndex == index
                                    ? ReaderPalette.action : ReaderPalette.divider,
                                    lineWidth: form.pendingGoalOptionIndex == index ? 1.1 : 0.6)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func pendingGoalContent(option: ReadingGoalProposalOption) -> some View {
        if let completion = option.completion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !completion.isEmpty {
            section(L("完成标准", "Completion criteria"), completion)
        }
    }

    private func syncPendingDraftIfNeeded(initial: Bool = false, force: Bool = false) {
        if case .pending(let id) = form.route {
            if let draft = pendingDraft(id: id) {
                syncPendingDraft(draft, force: force)
            } else if let record = model.readingGoalProposals[id], case .accepted(let link, _) = record.status {
                selectLink(link)
            } else {
                form.route = .list
            }
        } else if initial, let draft = pendingOverallDrafts.first {
            form.route = .pending(draft.id)
            syncPendingDraft(draft)
        }
    }

    private func syncPendingDraft(_ draft: ReadingGoalProposal, force: Bool = false) {
        guard force || form.pendingGoalID != draft.id || form.pendingGoalRevision != draft.revision else { return }
        form.pendingGoalID = draft.id
        form.pendingGoalRevision = draft.revision
        selectPendingOption(draft, index: 0)
    }

    private func selectPendingOption(_ draft: ReadingGoalProposal, index: Int) {
        guard draft.options.indices.contains(index) else { return }
        form.pendingGoalOptionIndex = index
        form.pendingGoalError = nil
    }

    private func confirmPendingDraft(_ draft: ReadingGoalProposal) {
        guard form.pendingGoalID == draft.id, form.pendingGoalRevision == draft.revision else { return }
        let index = form.pendingGoalOptionIndex
        guard draft.options.indices.contains(index) else {
            form.pendingGoalError = L("这条草案没有可确认的目标。", "This draft has no confirmable goal.")
            return
        }
        let option = draft.options[index]
        let selection = ReadingGoalProposalSelection(optionIndex: index, title: option.title)
        do {
            try model.confirmReadingGoalProposal(id: draft.id, revision: draft.revision, selections: [selection],
                focusedOption: index, scopeExplanation: nil)
            syncPendingDraftIfNeeded()
        } catch {
            form.pendingGoalError = error.localizedDescription
        }
    }

    private var backButton: some View {
        Button {
            form.selectedLink = nil
            form.selectedPendingChild = nil
            form.route = .list
        } label: {
            Label(L("全部主目标", "All main goals"), systemImage: "chevron.left")
        }
        .buttonStyle(.link)
        .controlSize(.small)
    }

    private func singleTreeOutline(_ goal: ReadingGoalSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L("目标树", "Goal tree"))
                    .font(InspectorText.section)
                Spacer(minLength: 0)
                Picker("", selection: $form.displayMode) {
                    Text(L("结构", "Outline")).tag(ReadingGoalDisplayMode.outline)
                    Text(L("关系图", "Graph")).tag(ReadingGoalDisplayMode.graph)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 132)
            }
            if form.displayMode == .outline {
                outlineBranch(goal)
            } else {
                ReadingGoalGraph(model: model, goal: goal, highlight: shownLink, panelState: form,
                                 pendingDrafts: model.pendingChildReadingProposals(goalID: goal.id),
                                 onSelect: selectAndFocusLink, onSelectPending: selectChildDraft)
            }
        }
        .padding(9)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("目标层级", "Goal hierarchy"))
    }

    private func outlineBranch(_ goal: ReadingGoalSession) -> some View {
        let root = ReadingGoalLink(goalID: goal.id)
        let numbers = goal.displayNumbers(in: model.goalSessions)
        let pending = Dictionary(grouping: model.pendingChildReadingProposals(goalID: goal.id)) { $0.parentLink?.taskID }
        let rootHasChildren = goal.tasks.contains { $0.parentTaskID == nil } || pending[nil]?.isEmpty == false
        return VStack(alignment: .leading, spacing: 3) {
            outlineButton(number: numbers?.root, title: goal.title, depth: 0, link: root,
                          isComplete: goal.completedAt != nil, isCurrent: root == model.activeGoalLink,
                          kind: rootKind(goal), hasChildren: rootHasChildren,
                          isCollapsed: form.collapsedOutlineTaskIDs.contains(goal.id),
                          collapseID: goal.id)
            if !form.collapsedOutlineTaskIDs.contains(goal.id) {
                pendingOutlineRows(pending[nil] ?? [], depth: 1)
            }
            ForEach(outlineRows(for: goal)) { row in
                let link = ReadingGoalLink(goalID: goal.id, taskID: row.task.id)
                outlineButton(number: numbers?.children[row.task.id], title: row.task.title,
                              depth: row.depth, link: link, isComplete: row.task.resolvedAt != nil,
                              isCurrent: link == model.activeGoalLink,
                              hasChildren: row.hasChildren || pending[row.task.id]?.isEmpty == false,
                              isCollapsed: row.isCollapsed,
                              collapseID: row.task.id)
                if !row.isCollapsed {
                    pendingOutlineRows(pending[row.task.id] ?? [], depth: row.depth + 1)
                }
            }
        }
    }

    private func pendingOutlineRows(_ drafts: [ReadingGoalProposal], depth: Int) -> some View {
        ForEach(drafts, id: \.id) { draft in
            ForEach(draft.options.indices, id: \.self) { index in
                let selection = PendingChildSelection(proposalID: draft.id, optionIndex: index)
                let selected = form.selectedPendingChild == selection
                Button {
                    selectChildDraft(draft, optionIndex: index)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: "clock")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(draft.options[index].title)
                                .font(InspectorText.label)
                                .multilineTextAlignment(.leading)
                                .lineLimit(2)
                            Text(L("待确认", "Awaiting confirmation"))
                                .font(InspectorText.detail)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 7)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(selected ? ReaderPalette.softAction : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 22 + 10 * CGFloat(min(depth, 4)))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(selection.nodeID)
            }
        }
    }

    private func outlineButton(number: String?, title: String, depth: Int, link: ReadingGoalLink?,
                               isComplete: Bool, isCurrent: Bool, kind: String? = nil,
                               hasChildren: Bool = false, isCollapsed: Bool = false,
                               collapseID: String? = nil) -> some View {
        let selected = form.selectedPendingChild == nil && shownLink == link
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            if hasChildren {
                Button {
                    toggleOutlineTask(collapseID)
                } label: {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 24)
                }
                .buttonStyle(.plain)
                .help(isCollapsed ? L("展开下级目标", "Expand child goals") : L("折叠下级目标", "Collapse child goals"))
            } else {
                Color.clear.frame(width: 20, height: 24)
            }
            Button {
                form.selectedPendingChild = nil
                form.selectedLink = link
                // A local unresolved node is the reader's current work item.
                // Selecting it from either view therefore updates the status
                // overlay immediately. Completed nodes remain browse-only.
                if let link, !isComplete, let goal = goal(for: link),
                   goal.source.paperID == model.selectedPaper?.id {
                    model.focusGoal(link)
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if let number {
                        Text("#\(number)")
                            .font(InspectorText.labelStrong.monospacedDigit())
                            .foregroundStyle(ReaderPalette.action)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(depth == 0 ? InspectorText.labelStrong : InspectorText.label)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if let kind {
                            Text(kind).font(InspectorText.detail).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if isComplete || isCurrent {
                        Image(systemName: isComplete ? "checkmark.circle.fill" : "target")
                            .foregroundStyle(isComplete ? ReaderPalette.ready : ReaderPalette.action)
                            .accessibilityLabel(isComplete ? L("已完成", "Completed") : L("当前目标", "Current goal"))
                    }
                }
                .padding(.vertical, 7)
                .padding(.trailing, 8)
                .padding(.leading, 8 + 10 * CGFloat(min(depth, 4)))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(selected ? ReaderPalette.softAction : .clear, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .padding(.leading, 2)
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 16) {
            planningStatus
            if let draft = selectedChildDraft, let selected = form.selectedPendingChild {
                childDraftDetail(draft, selected: selected)
            } else if let link = shownLink, let goal = goal(for: link) {
                if let taskID = link.taskID, let task = goal.tasks.first(where: { $0.id == taskID }) {
                    subgoalDetail(goal, task: task).id(task.id)
                } else {
                    rootDetail(goal).id(goal.id)
                }
            } else {
                unconfirmedDetail
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("目标详情", "Goal details"))
    }

    private func childDraftDetail(_ draft: ReadingGoalProposal, selected: PendingChildSelection) -> some View {
        ReadingGoalChildReview(proposal: draft, optionIndex: selected.optionIndex) { index in
            selectChildDraft(draft, optionIndex: index)
        } onConfirm: { selections, focus in
            try model.confirmReadingGoalProposal(id: draft.id, revision: draft.revision, selections: selections,
                                                 focusedOption: focus, scopeExplanation: nil)
            finishChildReview(id: draft.id)
        } onCancel: {
            model.cancelReadingGoalProposal(id: draft.id, revision: draft.revision)
            finishChildReview(id: draft.id)
        } details: { option in
            goalDetails(explanation: option.reason, evidence: option.sourceLabel,
                        anchors: option.evidenceAnchors, at: option.source ?? draft.source)
        }
        .id("\(draft.id):\(draft.revision)")
    }

    @ViewBuilder
    private func goalBreadcrumb(for link: ReadingGoalLink, in goal: ReadingGoalSession) -> some View {
        let links = breadcrumbLinks(for: link, in: goal)
        if links.count > 1 {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(links.enumerated()), id: \.offset) { index, item in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        selectLink(item.link)
                    } label: {
                        Text(item.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .font(index == links.count - 1 ? InspectorText.detailStrong : InspectorText.detail)
                    .foregroundStyle(index == links.count - 1 ? .primary : ReaderPalette.action)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(ReaderPalette.softAction.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private struct BreadcrumbItem {
        let link: ReadingGoalLink
        let title: String
    }

    private func breadcrumbLinks(for link: ReadingGoalLink,
                                 in goal: ReadingGoalSession) -> [BreadcrumbItem] {
        var links: [BreadcrumbItem] = [BreadcrumbItem(link: ReadingGoalLink(goalID: goal.id),
                                                       title: goal.title)]
        guard let taskID = link.taskID,
              let task = goal.tasks.first(where: { $0.id == taskID }) else { return links }
        var chain: [ReadingGoalTask] = []
        var current: ReadingGoalTask? = task
        var seen = Set<String>()
        while let item = current, seen.insert(item.id).inserted {
            chain.append(item)
            current = item.parentTaskID.flatMap { parentID in
                goal.tasks.first(where: { $0.id == parentID })
            }
        }
        for task in chain.reversed() {
            links.append(BreadcrumbItem(link: ReadingGoalLink(goalID: goal.id, taskID: task.id),
                                        title: task.title))
        }
        return links
    }

    private var unconfirmedDetail: some View {
        let draft = progress.draft?.options.first
        return VStack(alignment: .leading, spacing: 16) {
            if progress.phase == .needsConfirmation {
                section(L("动机", "Motivation"), progress.motivation)
            }
            goalHeading(number: "1", title: draft?.title ?? L("主目标", "Main goal"),
                        status: progress.phase.title, reference: pendingGoalReference)
            switch progress.phase {
            case .needsMotivation:
                section(L("动机", "Motivation"), L("写下你想从这篇文献中弄懂什么。", "What do you want to understand from this paper?"))
                Button(L("填写动机", "Enter motivation")) { beginMotivation() }
                    .buttonStyle(.borderedProminent)
            case .needsGeneration:
                section(L("动机", "Motivation"), progress.motivation)
                if let target = model.selectedPaper {
                    crossPaperExcerptsSection(target: target)
                }
                HStack {
                    Button(L("生成主目标", "Generate main goal"), systemImage: "sparkles") {
                        model.generateFinalReadingTask()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.readingGoalPlanning)
                    Button(L("编辑动机", "Edit motivation")) { beginMotivation() }
                        .disabled(model.readingGoalPlanning)
                }
            case .needsConfirmation:
                Button(L("查看待确认的主目标", "Review the main goal")) {
                    if let draft = pendingOverallDrafts.first {
                        form.route = .pending(draft.id)
                        syncPendingDraft(draft, force: true)
                    }
                }
                .buttonStyle(.borderedProminent)
            default:
                EmptyView()
            }
        }
    }

    private func rootDetail(_ goal: ReadingGoalSession) -> some View {
        let root = ReadingGoalLink(goalID: goal.id)
        let details = goal.savedGoalDetails
        return VStack(alignment: .leading, spacing: 16) {
            section(L("动机", "Motivation"),
                    goal.motivation ?? (goal.id == progress.finalTask?.id ? progress.motivation : nil))
            goalHeading(number: number(for: goal), title: goal.title,
                        status: goal.completedAt != nil ? L("已完成", "Completed")
                            : model.activeGoalLink == root ? L("当前目标", "Current goal")
                            : rootKind(goal),
                        reference: fullReference(for: root))
            HStack {
                if goal.completedAt != nil {
                    Button(L("导出阅读记录", "Export reading record")) { model.exportGoalRecord(goal) }
                } else if model.activeGoalLink == root {
                    Button(L("完成目标", "Complete goal")) { beginCompletion(goal) }
                    Button(L("暂停推进", "Pause")) { model.pauseGoalTracking() }
                } else {
                    Button(L("设为当前目标", "Set as current")) { model.focusGoal(root) }
                }
            }
            .controlSize(.small)
            section(L("完成标准", "Completion criteria"), goal.completionCriteria)
            if let record = goal.finalRecord?.trimmingCharacters(in: .whitespacesAndNewlines), !record.isEmpty {
                DisclosureGroup(L("阅读记录", "Reading record")) {
                    LatexText(source: record, bodyFont: InspectorText.bodyNSFont, allowsSelection: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 7)
                }
            }
            goalDetails(explanation: details.explanation, evidence: details.evidence,
                        anchors: goal.evidenceAnchors, at: goal.source, referenceOrigin: goal.referenceOrigin)
        }
    }

    private func subgoalDetail(_ goal: ReadingGoalSession, task: ReadingGoalTask) -> some View {
        let link = ReadingGoalLink(goalID: goal.id, taskID: task.id)
        let parent = goal.tasks.first { $0.id == task.parentTaskID }
        let parentLink = ReadingGoalLink(goalID: goal.id, taskID: parent?.id)
        let isCurrent = link == model.activeGoalLink
        return VStack(alignment: .leading, spacing: 16) {
            goalHeading(number: number(for: goal, task: task), title: task.title,
                        status: task.resolvedAt != nil ? L("已理解", "Understood")
                            : isCurrent ? L("当前目标", "Current goal") : L("子目标", "Sub-goal"),
                        reference: fullReference(for: link))
            Button {
                form.selectedLink = parentLink
            } label: {
                let parentMarker = number(for: goal, task: parent).map { "#\($0)" }
                let title = [parentMarker, parent?.title ?? goal.title].compactMap { $0 }.joined(separator: "  ")
                Label(L("上级目标", "Parent goal") + " · " + title, systemImage: "arrow.turn.up.left")
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.link)
            if task.resolvedAt == nil, goal.completedAt == nil {
                Button(isCurrent ? L("确认已理解", "Mark understood") : L("设为当前目标", "Set as current")) {
                    if isCurrent { beginResolution(task) } else { model.focusGoal(link) }
                }
                .controlSize(.small)
            }
            if task.question != task.title {
                section(L("当时的提问", "Original question"), task.question)
            }
            prerequisitesDetail(goal, task: task)
            section(L("完成标准", "Completion criteria"), task.completionCriteria)
            section(L("我的理解", "My understanding"), task.resolution)
            if let source = task.resolutionSource, source != task.source {
                sourceButton(source, title: L("打开解决依据", "Open resolution source"))
            }
            goalDetails(explanation: task.relationship, evidence: task.sourceLabel,
                        anchors: task.evidenceAnchors, at: task.source)
        }
    }

    private struct PrerequisiteOption: Identifiable {
        let owner: ReadingGoalSession
        let task: ReadingGoalTask
        var id: String { task.id }
    }

    private func prerequisitesDetail(_ goal: ReadingGoalSession, task: ReadingGoalTask) -> some View {
        let owners = model.goalSessions.filter {
            $0.source.paperID == goal.source.paperID && $0.source.documentHash == goal.source.documentHash
        }
        let prerequisiteOptions = owners.flatMap { owner in
            owner.tasks.map { PrerequisiteOption(owner: owner, task: $0) }
        }
        let canEdit = task.resolvedAt == nil && goal.completedAt == nil
        let prerequisites = task.prerequisiteTaskIDs.compactMap { id in
            prerequisiteOptions.first(where: { $0.task.id == id })
        }
        let available = prerequisiteOptions.filter { option in
            option.task.id != task.id && !task.prerequisiteTaskIDs.contains(option.task.id)
        }
        return VStack(alignment: .leading, spacing: 7) {
            Text(L("需要先理解", "Understand first")).font(InspectorText.section)
            if prerequisites.isEmpty {
                Text(L("可从其他主目标添加。",
                       "Add from another main goal."))
                    .font(InspectorText.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(prerequisites) { option in
                    let link = ReadingGoalLink(goalID: option.owner.id, taskID: option.task.id)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Button {
                            selectLink(link)
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(prerequisiteTitle(option))
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                if option.owner.id != goal.id {
                                    Text(option.owner.title)
                                        .font(InspectorText.detail)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.link)
                        Spacer(minLength: 0)
                        if canEdit {
                            Button {
                                _ = model.toggleGoalTaskPrerequisite(option.task.id, for: task.id, in: goal.id)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.plain)
                            .help(L("移除前置目标", "Remove prerequisite"))
                        }
                    }
                }
            }
            if !available.isEmpty, canEdit {
                Menu {
                    ForEach(owners) { owner in
                        let candidates = available.filter { $0.owner.id == owner.id }
                        if !candidates.isEmpty {
                            Menu(owner.title) {
                                ForEach(candidates) { option in
                                    Button {
                                        _ = model.toggleGoalTaskPrerequisite(option.task.id, for: task.id, in: goal.id)
                                    } label: {
                                        Text(prerequisiteTitle(option))
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Label(L("添加前置目标", "Add prerequisite"), systemImage: "plus.circle")
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
            }
        }
    }

    private func prerequisiteTitle(_ option: PrerequisiteOption) -> String {
        let number = option.owner.displayNumber(in: model.goalSessions, taskID: option.task.id)
        let marker = number.map {
            let link = ReadingGoalLink(goalID: option.owner.id, taskID: option.task.id)
            return displayReference(for: link, number: $0,
                                   fullForOtherPaper: option.owner.source.paperID != model.selectedPaper?.id)
        }
        return [marker, option.task.title].compactMap { $0 }.joined(separator: "  ")
    }

    private func goalHeading(number: String?, title: String, status: String,
                             reference: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let number {
                    Text("#\(number)").font(InspectorText.title.monospacedDigit()).foregroundStyle(ReaderPalette.action)
                }
                Text(title)
                    .font(InspectorText.title)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Text(status)
                    .font(InspectorText.detailStrong)
                    .foregroundStyle(.secondary)
                if let reference {
                    HStack(spacing: 4) {
                        Text(reference)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(reference, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(ReaderPalette.action)
                        .help(L("复制目标编号", "Copy goal reference"))
                        .accessibilityLabel(L("复制目标编号", "Copy goal reference"))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var planningStatus: some View {
        if model.readingGoalPlanning {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(progress.finalTask == nil ? L("正在分析文献和动机…", "Analyzing the paper and motivation…")
                     : L("正在拟定子目标…", "Drafting sub-goals…"))
            }
            .font(InspectorText.detail)
            .foregroundStyle(.secondary)
        } else if let error = model.readingGoalPlanningError {
            section(L("生成未完成", "Generation incomplete"), error)
            Button(L("重试", "Retry")) { model.retryReadingGoalPlan() }
        }
    }

    @ViewBuilder
    private func section(_ label: String, _ value: String?) -> some View {
        if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(label).font(InspectorText.section)
                detailText(value)
            }
        }
    }

    /// Keep paper support available without making every goal detail a full
    /// evidence block. The planner's reason and source label are the only
    /// human-facing text shown here; structured anchors keep their verified
    /// quotation and exact source buttons so the reader can jump back to the
    /// cited passage.
    private func goalDetails(explanation: String?, evidence: String?,
                             anchors: [ReadingGoalEvidence]?, at source: ReadingGoalSource,
                             sourceTitle: String? = nil,
                             referenceOrigin: ReadingGoalReferenceOrigin? = nil) -> some View {
        let trimmedExplanation = explanation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let evidenceEntries = (evidence.map(goalEvidenceEntries) ?? []).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let structured = usableEvidenceAnchors(anchors)
        return DisclosureGroup(L("详细说明", "Details")) {
            VStack(alignment: .leading, spacing: 8) {
                if let trimmedExplanation, !trimmedExplanation.isEmpty {
                    detailText(formattedGoalExplanation(trimmedExplanation))
                }
                if let referenceOrigin {
                    Text(L("从这里引用", "Cited from"))
                        .font(InspectorText.labelStrong)
                    if let quote = verifiedQuote(for: referenceOrigin.source) { quoteText(quote) }
                    sourceButton(referenceOrigin.source,
                                 title: "\(referenceOrigin.paperTitle) · [\(referenceOrigin.referenceLabel)]")
                }
                ForEach(Array(evidenceEntries.enumerated()), id: \.offset) { _, entry in
                    detailText(entry)
                }
                if structured.isEmpty {
                    if let quote = verifiedQuote(for: source),
                       !evidenceContainsQuote(quote, in: evidenceEntries) {
                        quoteText(quote)
                    }
                    sourceButton(source, title: sourceTitle ?? model.goalSourceLabel(source))
                } else {
                    evidenceRows(structured, legacyEvidence: evidenceEntries)
                }
            }
            .padding(.top, 5)
        }
    }

    /// Structured evidence keeps each paper-supported statement beside the
    /// source that supports it. Empty/legacy records continue to use the
    /// original free-text evidence and root page fallback above.
    private func evidenceRows(_ anchors: [ReadingGoalEvidence], legacyEvidence: [String] = []) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(anchors.enumerated()), id: \.offset) { index, anchor in
                let number = index + 1
                VStack(alignment: .leading, spacing: 4) {
                    if let quote = verifiedQuote(for: anchor.source),
                       !evidenceContainsQuote(quote, in: legacyEvidence) {
                        quoteText(quote)
                    }
                    detailText(anchor.summary)
                    sourceButton(anchor.source, title: model.goalSourceLabel(anchor.source))
                        .accessibilityLabel(L("查看原文 \(number)", "View source \(number)"))
                }
            }
        }
    }

    private func verifiedQuote(for source: ReadingGoalSource) -> String? {
        guard let contextID = source.contextID,
              let context = try? model.store.context(id: contextID),
              context.paperID == source.paperID,
              context.documentHash == source.documentHash,
              context.pageIndex == source.pageIndex else { return nil }
        let quote = context.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        return quote.isEmpty ? nil : quote
    }

    private func evidenceContainsQuote(_ quote: String, in entries: [String]) -> Bool {
        let normalizedQuote = normalizedEvidenceText(quote)
        guard normalizedQuote.count >= 8 else { return false }
        return entries.contains { entry in
            let normalizedEntry = normalizedEvidenceText(entry)
            if normalizedEntry.contains(normalizedQuote) { return true }
            guard let delimiter = normalizedEntry.range(of: " · ") else { return false }
            let legacyQuote = String(normalizedEntry[delimiter.upperBound...])
            return legacyQuote.count >= 8
                && (normalizedQuote.contains(legacyQuote) || legacyQuote.contains(normalizedQuote))
        }
    }

    private func normalizedEvidenceText(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func quoteText(_ quote: String) -> some View {
        let limit = 280
        let excerpt = quote.count > limit ? String(quote.prefix(limit)) + "…" : quote
        return Text("“\(excerpt)”")
            .font(InspectorText.detail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func usableEvidenceAnchors(_ anchors: [ReadingGoalEvidence]?) -> [ReadingGoalEvidence] {
        (anchors ?? []).filter {
            !$0.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func sourceButton(_ source: ReadingGoalSource, title: String) -> some View {
        Button(title, systemImage: "arrow.up.right") {
            if let onOpenSource { onOpenSource(source) } else { model.openGoalSource(source) }
        }
        .buttonStyle(.link)
    }

    private func detailText(_ value: String) -> some View {
        Text(value)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func goal(for link: ReadingGoalLink) -> ReadingGoalSession? {
        guard let goal = goalByID(link.goalID),
              link.taskID == nil || goal.tasks.contains(where: { $0.id == link.taskID }) else { return nil }
        return goal
    }

    private func selectLink(_ link: ReadingGoalLink) {
        guard let goal = goal(for: link) else { return }
        form.selectedPendingChild = nil
        form.selectedLink = link
        form.route = .goal(goal.id)
        let ancestors = breadcrumbLinks(for: link, in: goal).dropLast()
        form.collapsedOutlineTaskIDs.subtract(ancestors.map { $0.link.taskID ?? $0.link.goalID })
    }

    private func selectAndFocusLink(_ link: ReadingGoalLink) {
        selectLink(link)
        guard let goal = goal(for: link),
              goal.source.paperID == model.selectedPaper?.id,
              goal.completedAt == nil else { return }
        if let taskID = link.taskID,
           goal.tasks.first(where: { $0.id == taskID })?.resolvedAt != nil {
            return
        }
        model.focusGoal(link)
    }

    private func number(for goal: ReadingGoalSession, task: ReadingGoalTask? = nil) -> String? {
        goal.displayNumber(in: model.goalSessions, taskID: task?.id)
    }

    /// Keep rows compact inside the current paper, but make a reference
    /// unambiguous whenever it points at another paper. The detail view uses
    /// the full reference in both cases so it can be copied into a question.
    private func displayReference(for link: ReadingGoalLink, number: String,
                                  fullForOtherPaper: Bool) -> String {
        guard fullForOtherPaper else { return number }
        return model.goalReference(link) ?? number
    }

    private func fullReference(for link: ReadingGoalLink) -> String? {
        model.goalReference(link)
    }

    private var pendingGoalReference: String {
        guard let paperID = model.selectedPaper?.id else { return "1" }
        return model.projectCode(for: paperID).map { "\($0)-1" } ?? "1"
    }

    private func rootKind(_ goal: ReadingGoalSession) -> String {
        if goal.isDocumentBasedFinalTask { return L("主目标", "Main goal") }
        if let primary = progress.finalTask, goal.createdAt < primary.createdAt,
           goal.source.paperID == primary.source.paperID {
            return L("旧版记录", "Earlier record")
        }
        if progress.finalTask == nil, goal.source.paperID == model.selectedPaper?.id {
            return L("旧版记录", "Earlier record")
        }
        return L("新的主目标", "New main goal")
    }

    private struct OutlineRow: Identifiable {
        let task: ReadingGoalTask
        let depth: Int
        let hasChildren: Bool
        let isCollapsed: Bool
        var id: String { task.id }
    }

    private func outlineRows(for goal: ReadingGoalSession) -> [OutlineRow] {
        guard !form.collapsedOutlineTaskIDs.contains(goal.id) else { return [] }
        let children = Dictionary(grouping: goal.tasks, by: \.parentTaskID)
        var seen = Set<String>()
        var rows: [OutlineRow] = []
        func append(_ task: ReadingGoalTask, depth: Int, visible: Bool) {
            guard seen.insert(task.id).inserted else { return }
            let childTasks = children[task.id] ?? []
            let collapsed = form.collapsedOutlineTaskIDs.contains(task.id)
            if visible {
                rows.append(OutlineRow(task: task, depth: depth, hasChildren: !childTasks.isEmpty,
                                      isCollapsed: collapsed))
            }
            for child in childTasks { append(child, depth: depth + 1, visible: visible && !collapsed) }
        }
        for task in children[nil] ?? [] { append(task, depth: 1, visible: true) }
        for task in goal.tasks where !seen.contains(task.id) { append(task, depth: 1, visible: true) }
        return rows
    }

    private func toggleOutlineTask(_ taskID: String?) {
        guard let taskID else { return }
        if form.collapsedOutlineTaskIDs.contains(taskID) {
            form.collapsedOutlineTaskIDs.remove(taskID)
        } else {
            form.collapsedOutlineTaskIDs.insert(taskID)
        }
    }
}

struct ReadingGoalTaskResolutionSheet: View {
    @ObservedObject var model: AppModel
    let task: ReadingGoalTask
    let sourceMessage: PaperChatMessage?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = ReadingGoalTaskResolutionState()

    init(model: AppModel, task: ReadingGoalTask, sourceMessage: PaperChatMessage? = nil) {
        self.model = model
        self.task = task
        self.sourceMessage = sourceMessage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("确认这个子目标", "Confirm this sub-goal"), systemImage: "checkmark.circle")
                    .font(InspectorText.title)
                Spacer()
                Button(L("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(task.title)
                .font(InspectorText.section)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("写下你的理解。", "Write what you understand."))
                .font(InspectorText.detail)
                .foregroundStyle(.secondary)
            TextEditor(text: $form.understanding)
                .font(InspectorText.editable)
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 140, maxHeight: 220)
                .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
            HStack {
                Button(L("回到出处", "Open source")) { model.openGoalSource(task.source) }
                    .buttonStyle(.link)
                Spacer()
                Button(L("确认已理解", "Confirm understanding")) {
                    guard !form.understanding.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    if model.resolveGoalTask(task.id, understanding: form.understanding, from: sourceMessage) { dismiss() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(form.understanding.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(minWidth: 520, maxWidth: 520, minHeight: 300)
        .font(InspectorText.body)
        .onAppear { form.understanding = task.resolution ?? "" }
    }
}

private struct GoalGraphNode: Identifiable {
    let id: String
    let link: ReadingGoalLink
    let title: String
    let reference: String?
    let depth: Int
    let resolved: Bool
    let isCurrent: Bool
    let isSelected: Bool
    let isExternal: Bool
    let ownerTitle: String?
    var pendingSelection: PendingChildSelection? = nil
}

private struct GoalGraphEdge: Identifiable {
    let id: String
    let from: String
    let to: String
    let isPrerequisite: Bool
}

private struct GoalGraphLayout {
    let nodes: [GoalGraphNode]
    let edges: [GoalGraphEdge]
    let positions: [String: CGPoint]
    let size: CGSize
}

private struct GoalGraphScrollTarget: NSViewRepresentable, Equatable {
    let id: String
    let location: CGPoint
    let cardSize: CGSize
    let showsFullGraph: Bool
    let request: Int

    final class Coordinator {
        var target: GoalGraphScrollTarget?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.target != self else { return }
        coordinator.target = self
        // Wait for SwiftUI to install the content and lay out the scroll view.
        DispatchQueue.main.async { [weak view, weak coordinator] in
            guard coordinator?.target == self, let view, let scroll = view.enclosingScrollView,
                  let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let origin = view.convert(NSPoint(x: view.bounds.minX,
                y: view.isFlipped ? view.bounds.minY : view.bounds.maxY), to: document)
            let centerX = origin.x + location.x + cardSize.width / 2
            let offsetY = location.y + cardSize.height / 2
            let centerY = origin.y + (document.isFlipped ? offsetY : -offsetY)
            let visible = clip.bounds.size
            let bounds = document.bounds
            let x = max(bounds.minX, min(centerX - visible.width / 2, bounds.maxX - visible.width))
            let y = max(bounds.minY, min(centerY - visible.height / 2, bounds.maxY - visible.height))
            clip.scroll(to: NSPoint(x: x, y: y))
            scroll.reflectScrolledClipView(clip)
        }
    }
}

private struct ReadingGoalGraph: View {
    @ObservedObject var model: AppModel
    let goal: ReadingGoalSession
    let highlight: ReadingGoalLink?
    @ObservedObject var panelState: ReadingGoalPanelState
    let pendingDrafts: [ReadingGoalProposal]
    let onSelect: (ReadingGoalLink) -> Void
    let onSelectPending: (ReadingGoalProposal, Int) -> Void

    private let nodeWidth: CGFloat = 174
    private let nodeHeight: CGFloat = 66
    private let columnStep: CGFloat = 207
    private let rowStep: CGFloat = 86
    private let margin: CGFloat = 24

    private var currentLink: ReadingGoalLink {
        highlight ?? model.activeGoalLink ?? ReadingGoalLink(goalID: goal.id)
    }

    private var activeLinkForLocate: ReadingGoalLink {
        guard let active = model.activeGoalLink else {
            return ReadingGoalLink(goalID: goal.id)
        }
        if active.goalID == goal.id {
            return active
        }
        if let taskID = active.taskID,
           goal.tasks.contains(where: { $0.prerequisiteTaskIDs.contains(taskID) }) {
            return active
        }
        return ReadingGoalLink(goalID: goal.id)
    }

    private var visibleNodeIDs: Set<String> {
        let rootTaskIDs = Set(goal.tasks.map(\.id))
        let allReferences = Set(goal.tasks.flatMap(\.prerequisiteTaskIDs))
        if panelState.graphShowsFullGraph {
            return Set([goal.id]).union(rootTaskIDs).union(allReferences)
        }

        var ids = Set<String>([goal.id])
        let focus = currentLink

        func addAncestors(of taskID: String) {
            var cursor = taskID
            var seen = Set<String>()
            while seen.insert(cursor).inserted,
                  let task = goal.tasks.first(where: { $0.id == cursor }) {
                ids.insert(task.id)
                guard let parentID = task.parentTaskID else { break }
                ids.insert(parentID)
                cursor = parentID
            }
        }

        for draft in pendingDrafts {
            if let taskID = draft.parentLink?.taskID { addAncestors(of: taskID) }
        }

        let anchorTaskID: String?
        if focus.goalID == goal.id {
            anchorTaskID = focus.taskID
            if let taskID = focus.taskID { addAncestors(of: taskID) }
        } else {
            // A current task can belong to another root. Keep it visible as a
            // dashed external node and show the root tasks that depend on it.
            anchorTaskID = focus.taskID
            if let taskID = focus.taskID { ids.insert(taskID) }
        }

        if let anchorTaskID {
            for task in goal.tasks where task.parentTaskID == anchorTaskID {
                ids.insert(task.id)
            }
            for task in goal.tasks where task.prerequisiteTaskIDs.contains(anchorTaskID) {
                ids.insert(task.id)
                addAncestors(of: task.id)
            }
            if let task = goal.tasks.first(where: { $0.id == anchorTaskID }) {
                for id in task.prerequisiteTaskIDs {
                    ids.insert(id)
                    addAncestors(of: id)
                }
            }
        } else {
            // The initial view is a readable neighborhood instead of every
            // historical task in the project.
            for task in goal.tasks where task.parentTaskID == nil {
                ids.insert(task.id)
                for id in task.prerequisiteTaskIDs {
                    ids.insert(id)
                    addAncestors(of: id)
                }
            }
        }
        return ids
    }

    private func isHighlighted(_ edge: GoalGraphEdge) -> Bool {
        if let pending = panelState.selectedPendingChild { return edge.to == pending.nodeID }
        guard let highlight else { return false }
        let selectedID = highlight.taskID ?? highlight.goalID
        return edge.from == selectedID || edge.to == selectedID
    }

    private var layout: GoalGraphLayout {
        let numbers = goal.displayNumbers(in: model.goalSessions)
        let visible = visibleNodeIDs
        var nodes: [GoalGraphNode] = []
        var edges: [GoalGraphEdge] = []

        var children: [String: [String]] = [:]
        for task in goal.tasks where visible.contains(task.id) {
            let parentID = task.parentTaskID.flatMap { visible.contains($0) ? $0 : nil } ?? goal.id
            children[parentID, default: []].append(task.id)
        }
        for draft in pendingDrafts {
            guard let parent = draft.parentLink else { continue }
            let parentID = parent.taskID ?? parent.goalID
            guard visible.contains(parentID) else { continue }
            for index in draft.options.indices {
                let selection = PendingChildSelection(proposalID: draft.id, optionIndex: index)
                children[parentID, default: []].append(selection.nodeID)
            }
        }

        // Tidy tree: leaves take consecutive rows and every parent sits at the
        // average of its children, so hierarchy edges stay short and parallel.
        var yByID: [String: CGFloat] = [:]
        var depthByID: [String: Int] = [goal.id: 0]
        var placed = Set<String>([goal.id])
        var nextLeaf = 0
        func place(_ id: String) {
            let kids = (children[id] ?? []).filter { !placed.contains($0) }
            if kids.isEmpty {
                yByID[id] = CGFloat(nextLeaf) * rowStep
                nextLeaf += 1
                return
            }
            for kid in kids {
                placed.insert(kid)
                depthByID[kid] = (depthByID[id] ?? 0) + 1
                place(kid)
            }
            let ys = kids.compactMap { yByID[$0] }
            yByID[id] = ys.reduce(0, +) / CGFloat(max(ys.count, 1))
        }
        place(goal.id)
        for task in goal.tasks where visible.contains(task.id) && !placed.contains(task.id) {
            depthByID[task.id] = 1
            placed.insert(task.id)
            place(task.id)
        }

        // Keep the root separate. Sorting the combined array and then calling
        // dropFirst() used to lose whichever node happened to be highest.
        var rowOrder = goal.tasks.map(\.id).filter { visible.contains($0) }
        rowOrder.sort {
            let lhsY = yByID[$0] ?? 0
            let rhsY = yByID[$1] ?? 0
            if lhsY != rhsY { return lhsY < rhsY }
            let lhsDepth = depthByID[$0] ?? 0
            let rhsDepth = depthByID[$1] ?? 0
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            return $0 < $1
        }

        nodes.append(GoalGraphNode(id: goal.id, link: ReadingGoalLink(goalID: goal.id),
                                   title: goal.title, reference: reference(for: ReadingGoalLink(goalID: goal.id),
                                                                          number: numbers?.root,
                                                                          paperID: goal.source.paperID),
                                   depth: 0, resolved: goal.completedAt != nil,
                                   isCurrent: ReadingGoalLink(goalID: goal.id) == model.activeGoalLink,
                                   isSelected: panelState.selectedPendingChild == nil && ReadingGoalLink(goalID: goal.id) == highlight,
                                   isExternal: false, ownerTitle: nil))
        for id in rowOrder {
            guard let task = goal.tasks.first(where: { $0.id == id }) else { continue }
            let link = ReadingGoalLink(goalID: goal.id, taskID: task.id)
            nodes.append(GoalGraphNode(id: task.id, link: link, title: task.title,
                                       reference: reference(for: link,
                                                            number: numbers?.children[task.id],
                                                            paperID: goal.source.paperID),
                                       depth: depthByID[task.id] ?? 1,
                                       resolved: task.resolvedAt != nil,
                                       isCurrent: link == model.activeGoalLink,
                                       isSelected: panelState.selectedPendingChild == nil && link == highlight,
                                       isExternal: false, ownerTitle: nil))
        }

        for draft in pendingDrafts {
            guard let parent = draft.parentLink else { continue }
            for (index, option) in draft.options.enumerated() {
                let selection = PendingChildSelection(proposalID: draft.id, optionIndex: index)
                guard let depth = depthByID[selection.nodeID] else { continue }
                nodes.append(GoalGraphNode(id: selection.nodeID, link: parent, title: option.title,
                    reference: nil, depth: depth, resolved: false, isCurrent: false,
                    isSelected: panelState.selectedPendingChild == selection, isExternal: false,
                    ownerTitle: nil, pendingSelection: selection))
                edges.append(GoalGraphEdge(id: "parent-\(selection.nodeID)", from: parent.taskID ?? parent.goalID,
                                           to: selection.nodeID, isPrerequisite: false))
            }
        }

        let hierarchyIDs = Set(nodes.map(\.id))
        for task in goal.tasks where visible.contains(task.id) {
            let parentID = task.parentTaskID ?? goal.id
            guard hierarchyIDs.contains(parentID), hierarchyIDs.contains(task.id) else { continue }
            edges.append(GoalGraphEdge(id: "parent-\(task.id)",
                                       from: parentID, to: task.id, isPrerequisite: false))
        }

        let internalIDs = hierarchyIDs
        let referencedIDs = Set(goal.tasks
            .filter { visible.contains($0.id) }
            .flatMap(\.prerequisiteTaskIDs))
            .union(visible.subtracting(internalIDs))
        let externalIDs = referencedIDs.subtracting(internalIDs)
        let maxDepth = depthByID.values.max() ?? 0
        var externalY: [String: CGFloat] = [:]
        for id in externalIDs.sorted() {
            let sources = goal.tasks.filter { visible.contains($0.id) && $0.prerequisiteTaskIDs.contains(id) }
            let ys = sources.compactMap { yByID[$0.id] }
            externalY[id] = ys.isEmpty ? 0 : ys.reduce(0, +) / CGFloat(ys.count)
        }
        var usedExternalY: [CGFloat] = []
        for id in externalIDs.sorted() {
            guard let (owner, task) = Self.owner(of: id, paperID: goal.source.paperID, documentHash: goal.source.documentHash,
                                                 sessions: model.goalSessions) else { continue }
            var y = externalY[id] ?? 0
            while usedExternalY.contains(where: { abs($0 - y) < rowStep * 0.9 }) { y += rowStep }
            usedExternalY.append(y)
            yByID[id] = y
            let link = ReadingGoalLink(goalID: owner.id, taskID: task.id)
            nodes.append(GoalGraphNode(id: task.id, link: link, title: task.title,
                                       reference: reference(for: link,
                                                            number: owner.displayNumber(in: model.goalSessions,
                                                                                        taskID: task.id),
                                                            paperID: owner.source.paperID),
                                       depth: maxDepth + 1, resolved: task.resolvedAt != nil,
                                       isCurrent: link == model.activeGoalLink,
                                       isSelected: panelState.selectedPendingChild == nil && link == highlight,
                                       isExternal: true, ownerTitle: owner.title))
        }

        let nodeIDs = Set(nodes.map(\.id))
        for task in goal.tasks where visible.contains(task.id) {
            for prerequisite in task.prerequisiteTaskIDs where yByID[prerequisite] != nil {
                guard nodeIDs.contains(task.id), nodeIDs.contains(prerequisite) else { continue }
                edges.append(GoalGraphEdge(id: "prereq-\(task.id)-\(prerequisite)",
                                           from: task.id, to: prerequisite, isPrerequisite: true))
            }
        }

        var positions: [String: CGPoint] = [:]
        var maxY: CGFloat = 0
        let maxNodeDepth = nodes.map(\.depth).max() ?? 0
        for node in nodes {
            let y = yByID[node.id] ?? 0
            maxY = max(maxY, y)
            positions[node.id] = CGPoint(x: margin + CGFloat(node.depth) * columnStep,
                                         y: margin + y)
        }
        let size = CGSize(width: margin * 2 + CGFloat(maxNodeDepth) * columnStep + nodeWidth,
                          height: margin * 2 + maxY + nodeHeight)
        return GoalGraphLayout(nodes: nodes, edges: edges, positions: positions, size: size)
    }

    private func reference(for link: ReadingGoalLink, number: String?, paperID: String) -> String? {
        guard let number else { return nil }
        if paperID == model.selectedPaper?.id { return number }
        return model.goalReference(link) ?? number
    }

    private static func owner(of taskID: String, paperID: String, documentHash: String,
                              sessions: [ReadingGoalSession]) -> (ReadingGoalSession, ReadingGoalTask)? {
        for session in sessions where session.source.paperID == paperID && session.source.documentHash == documentHash {
            if let task = session.tasks.first(where: { $0.id == taskID }) { return (session, task) }
        }
        return nil
    }

    var body: some View {
        let layout = self.layout
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    panelState.graphShowsFullGraph.toggle()
                } label: {
                    if panelState.graphShowsFullGraph {
                        Label(L("查看当前分支", "Show branch"), systemImage: "scope")
                    } else {
                        Label(L("查看全图", "Show all"), systemImage: "rectangle.expand.vertical")
                    }
                }
                .buttonStyle(.borderless)
                Spacer(minLength: 8)
                Button {
                    panelState.graphShowsFullGraph = false
                    onSelect(activeLinkForLocate)
                    panelState.graphLocationRequest += 1
                } label: {
                    Label(L("定位当前", "Locate current"), systemImage: "target")
                }
                .buttonStyle(.borderless)
            }
            .font(.system(size: 10, weight: .medium))

            ScrollView([.horizontal, .vertical], showsIndicators: true) {
                ZStack(alignment: .topLeading) {
                    let focusedID = panelState.selectedPendingChild?.nodeID ?? currentLink.taskID ?? currentLink.goalID
                    if let location = layout.positions[focusedID] {
                        GoalGraphScrollTarget(id: focusedID, location: location,
                            cardSize: CGSize(width: nodeWidth, height: nodeHeight),
                            showsFullGraph: panelState.graphShowsFullGraph,
                            request: panelState.graphLocationRequest)
                            .frame(width: 1, height: 1)
                            .accessibilityHidden(true)
                    }
                    Canvas { context, _ in
                        for edge in layout.edges {
                            guard let startPoint = layout.positions[edge.from],
                                  let endPoint = layout.positions[edge.to] else { continue }
                            let start = CGPoint(x: startPoint.x + nodeWidth,
                                                y: startPoint.y + nodeHeight / 2)
                            let end = CGPoint(x: endPoint.x,
                                              y: endPoint.y + nodeHeight / 2)
                            let active = isHighlighted(edge)
                            if edge.isPrerequisite {
                                let sameColumn = startPoint.x == endPoint.x
                                let rightward = endPoint.x > startPoint.x
                                let start = CGPoint(x: startPoint.x + (rightward || sameColumn ? nodeWidth : 0), y: start.y)
                                let end = CGPoint(x: endPoint.x + (rightward ? 0 : nodeWidth), y: end.y)
                                var path = Path()
                                path.move(to: end)
                                let lift: CGFloat = start.y >= end.y ? -28 : 28
                                let control = CGPoint(x: (start.x + end.x) / 2 + (sameColumn ? 38 : 0),
                                                      y: (start.y + end.y) / 2 + lift)
                                path.addQuadCurve(to: start, control: control)
                                let color = ReaderPalette.action.opacity(active ? 0.95 : 0.38)
                                context.stroke(path, with: .color(color),
                                               style: StrokeStyle(lineWidth: active ? 1.8 : 1.1,
                                                                  dash: [5, 3]))
                                let dx = end.x - control.x
                                let dy = end.y - control.y
                                let length = max(sqrt(dx * dx + dy * dy), 1)
                                let ux = dx / length
                                let uy = dy / length
                                let px = -uy
                                let py = ux
                                let base = CGPoint(x: end.x - ux * 7, y: end.y - uy * 7)
                                var arrow = Path()
                                arrow.move(to: end)
                                arrow.addLine(to: CGPoint(x: base.x + px * 3, y: base.y + py * 3))
                                arrow.addLine(to: CGPoint(x: base.x - px * 3, y: base.y - py * 3))
                                arrow.closeSubpath()
                                context.fill(arrow,
                                             with: .color(ReaderPalette.action.opacity(active ? 1 : 0.55)))
                            } else {
                                var path = Path()
                                path.move(to: start)
                                let midX = (start.x + end.x) / 2
                                path.addCurve(to: end,
                                              control1: CGPoint(x: midX, y: start.y),
                                              control2: CGPoint(x: midX, y: end.y))
                                context.stroke(path,
                                               with: .color(ReaderPalette.divider.opacity(active ? 0.9 : 0.7)),
                                               style: StrokeStyle(lineWidth: active ? 1.4 : 0.9))
                            }
                        }
                    }
                    .frame(width: layout.size.width, height: layout.size.height)

                    ForEach(layout.nodes) { node in
                        Button {
                            if let selection = node.pendingSelection,
                               let proposal = pendingDrafts.first(where: { $0.id == selection.proposalID }) {
                                onSelectPending(proposal, selection.optionIndex)
                            } else {
                                onSelect(node.link)
                            }
                        } label: { nodeView(node) }
                            .buttonStyle(.plain)
                            .frame(width: nodeWidth, height: nodeHeight, alignment: .leading)
                            .id(node.id)
                            .padding(.leading, layout.positions[node.id]?.x ?? 0)
                            .padding(.top, layout.positions[node.id]?.y ?? 0)
                            .accessibilityIdentifier(node.id)
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
            }
            .frame(height: min(310, max(120, layout.size.height)))
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Rectangle().fill(ReaderPalette.divider).frame(width: 14, height: 1)
                    Text(L("层级", "Hierarchy"))
                }
                HStack(spacing: 4) {
                    Rectangle().fill(ReaderPalette.action)
                        .frame(width: 14, height: 1)
                        .overlay {
                            Rectangle().stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                                .foregroundStyle(ReaderPalette.action)
                        }
                    Text(L("前置关联", "Prerequisite"))
                }
            }
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
        }
    }

    private func nodeView(_ node: GoalGraphNode) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if let reference = node.reference {
                    Text(reference)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ReaderPalette.action)
                }
                if node.pendingSelection != nil {
                    Label(L("待确认", "Awaiting confirmation"), systemImage: "clock")
                        .font(InspectorText.detail)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if node.resolved {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(ReaderPalette.ready)
                }
            }
            Text(node.title)
                .font(.system(size: 11.5))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if let owner = node.ownerTitle {
                Text(owner)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(width: nodeWidth, height: nodeHeight, alignment: .topLeading)
        .background(node.isSelected ? ReaderPalette.softAction : ReaderPalette.surface,
                    in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(node.isCurrent || node.isSelected ? ReaderPalette.action : ReaderPalette.divider,
                        style: StrokeStyle(lineWidth: node.isCurrent ? 1.5 : node.isSelected ? 1.1 : 0.6,
                                           dash: node.isExternal || node.pendingSelection != nil ? [3, 2] : []))
        }
        .help(node.title)
        .contentShape(Rectangle())
    }
}
