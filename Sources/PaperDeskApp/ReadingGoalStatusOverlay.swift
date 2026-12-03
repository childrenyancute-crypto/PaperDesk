import SwiftUI
import PaperDeskCore

struct ReadingGoalStatusOverlay: View {
    @ObservedObject var model: AppModel
    let onOpenGoals: (ReadingGoalLink) -> Void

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

    var body: some View {
        if let goal = visibleGoal {
            let paused = activeGoal == nil
            let task = paused ? nil : goal.tasks.first { $0.id == goal.currentTaskID && $0.resolvedAt == nil }
            let root = ReadingGoalLink(goalID: goal.id)
            let target = ReadingGoalLink(goalID: goal.id, taskID: task?.id)
            let status = paused ? L("阅读目标已暂停", "Reading goal paused") : L("当前阅读目标", "Current reading goal")
            let title = labelledTitle(task?.title ?? goal.title, for: target)
            let parent = task.map { _ in labelledTitle(goal.title, for: root) }

            Button { onOpenGoals(target) } label: {
                card(title: title, parent: parent, paused: paused)
            }
            .buttonStyle(.plain)
            .help(L("查看这个阅读目标", "Show this reading goal"))
            .accessibilityLabel(status)
            .accessibilityValue([title, parent].compactMap { $0 }.joined(separator: " · "))
            .accessibilityIdentifier("reading-goal-status-overlay")
        }
    }

    private func labelledTitle(_ title: String, for link: ReadingGoalLink) -> String {
        guard let reference = model.goalReference(link) else { return title }
        return "\(reference) · \(title)"
    }

    private func card(title: String, parent: String?, paused: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: paused ? "pause.circle" : "target")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(paused ? Color.secondary : ReaderPalette.ready)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                if paused {
                    Text(L("阅读目标已暂停", "Reading goal paused"))
                        .font(InspectorText.detail)
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(InspectorText.labelStrong)
                    .lineLimit(2)
                if let parent {
                    Text(parent)
                        .font(InspectorText.detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: 235, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(ReaderPalette.inspector.opacity(0.96), in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).stroke(ReaderPalette.divider, lineWidth: 0.8) }
        .shadow(color: .black.opacity(0.13), radius: 5, y: 2)
    }
}
