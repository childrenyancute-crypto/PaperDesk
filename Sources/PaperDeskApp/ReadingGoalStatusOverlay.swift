import SwiftUI
import PaperDeskCore

private final class GoalBookmarkState: ObservableObject {
    @Published var expanded = false
    @Published var openedOnce = false
    @Published var statusSelection: ReadingGoalLink?
}

/// A small bookmark for the current paper's reading goal. The complete goal
/// panel stays mounted while the bookmark is collapsed, so a draft in one of
/// the goal forms survives a temporary collapse.
struct ReadingGoalStatusOverlay: View {
    @ObservedObject var model: AppModel
    @StateObject private var form = GoalBookmarkState()


    private let accent = Color(red: 0.10, green: 0.52, blue: 0.47)
    let available: CGSize

    private var panelWidth: CGFloat {
        min(max(0, available.width), min(600, max(520, available.width * 0.68)))
    }

    private var panelHeight: CGFloat {
        // Keep the header and the default question bubble clear of the scroll area.
        max(0, min(380, panelWidth * 0.70, available.height - 86) - 44)
    }

    private var collapsedWidth: CGFloat {
        min(panelWidth, max(310, panelWidth * 0.62))
    }

    private var selectedPaperID: String? { model.selectedPaper?.id }

    private var activeGoal: ReadingGoalSession? {
        guard let paper = model.selectedPaper,
              let goal = model.activeGoalSession,
              goal.source.paperID == paper.id,
              goal.completedAt == nil else { return nil }
        return goal
    }

    private var visibleGoal: ReadingGoalSession? {
        if let activeGoal { return activeGoal }
        let progress = model.readingGoalProgress
        return progress.phase == .paused ? progress.finalTask : nil
    }

    private var visibleTask: ReadingGoalTask? {
        guard let goal = visibleGoal, goal.id == activeGoal?.id else { return nil }
        return goal.tasks.first { $0.id == goal.currentTaskID && $0.resolvedAt == nil }
    }

    private var goalTitle: String {
        if let task = visibleTask, !task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return task.title
        }
        if let goal = visibleGoal, !goal.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return goal.title
        }
        let progress = model.readingGoalProgress
        if let title = progress.draft?.options.first?.title,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        if progress.phase == .completed { return L("已完成的目标", "Completed goals") }
        return L("设置阅读目标", "Set a reading goal")
    }

    private var goalStatus: String {
        if visibleGoal == nil {
            let phase = model.readingGoalProgress.phase
            return phase == .needsConfirmation ? L("待确认", "Awaiting confirmation") : L("目标", "Goal")
        }
        return model.readingGoalProgress.phase == .paused
            ? L("已暂停", "Paused")
            : L("目标", "Goal")
    }

    private var taskProgress: String? {
        guard let goal = activeGoal, !goal.tasks.isEmpty,
              let taskID = goal.currentTaskID,
              let index = goal.tasks.firstIndex(where: { $0.id == taskID }) else { return nil }
        return "\(index + 1)/\(goal.tasks.count)"
    }

    private var hasUnreadGoal: Bool {
        guard let paperID = selectedPaperID else { return false }
        return model.hasUnreadWrite(.goal, paperID: paperID)
    }

    var body: some View {
        if model.selectedPaper != nil {
            VStack(alignment: .leading, spacing: 0) {
                opener
                ReadingGoalPanel(model: model, statusSelection: $form.statusSelection)
                    .frame(width: form.expanded ? panelWidth : 0, height: form.expanded ? panelHeight : 0, alignment: .top)
                    .clipped()
                    .opacity(form.expanded ? 1 : 0)
                    .allowsHitTesting(form.expanded)
                    .accessibilityHidden(!form.expanded)
            }
            .frame(width: form.expanded ? panelWidth : collapsedWidth, alignment: .topLeading)
            .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(ReaderPalette.divider, lineWidth: 0.7)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(accent)
                    .frame(width: 3)
                    .clipShape(RoundedRectangle(cornerRadius: 1.5))
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.14), radius: 7, y: 3)
            .onAppear {
                if model.readingGoalReviewRequest?.paperID == selectedPaperID { form.expanded = true }
            }
            .onChange(of: model.readingGoalReviewRequest) { _, request in
                guard request?.paperID == selectedPaperID else { return }
                form.openedOnce = true
                form.expanded = true
            }
            .onChange(of: selectedPaperID) { _, _ in
                // The panel itself resets its route for the new paper. Clear
                // only a link that belongs to the previous paper, keeping an
                // in-progress form mounted instead of discarding its draft.
                form.statusSelection = nil
            }
        }
    }

    private var opener: some View {
        Button {
            if !form.expanded, let paperID = selectedPaperID {
                model.markWritesAsRead(.goal, paperID: paperID)
            }
            if !form.expanded, !form.openedOnce, let goal = visibleGoal, !hasUnreadGoal {
                let task = visibleTask
                form.statusSelection = ReadingGoalLink(goalID: goal.id, taskID: task?.id)
            } else {
                form.statusSelection = nil
            }
            form.openedOnce = true
            withAnimation(.easeInOut(duration: 0.18)) { form.expanded.toggle() }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "target")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                if goalStatus != L("目标", "Goal") {
                    Text(goalStatus).font(InspectorText.detail).foregroundStyle(accent)
                }
                Text(goalTitle)
                    .font(InspectorText.section)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                if let taskProgress {
                    Text(taskProgress)
                        .font(InspectorText.detail)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if hasUnreadGoal {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(L("有新的目标内容", "New goal content"))
                }
                Image(systemName: form.expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(form.expanded ? L("收起阅读目标", "Collapse reading goal") : L("展开阅读目标", "Expand reading goal"))
        .accessibilityLabel(goalStatus)
        .accessibilityValue(goalTitle)
        .accessibilityIdentifier("reading-goal-status-overlay")
    }
}
