import SwiftUI
import PaperDeskCore

private extension AnswerFeedbackRating {
    var label: String {
        self == .helpful ? L("有帮助", "Helpful") : L("还卡着", "Still stuck")
    }

    var icon: String { self == .helpful ? "hand.thumbsup" : "questionmark.circle" }
    var color: Color { self == .helpful ? .teal : .orange }
}

private final class FeedbackForm: ObservableObject {
    @Published var presented = false
    @Published var comment = ""
}

struct AnswerFeedbackButtons: View {
    @ObservedObject var model: AppModel
    let answerID: String
    @StateObject private var form = FeedbackForm()
    @FocusState private var writing: Bool

    private var saved: AnswerFeedback? { model.answerFeedback[answerID] }

    var body: some View {
        HStack(spacing: 4) {
            ratingButton(.helpful)
            ratingButton(.blocked)
            if let saved {
                Button(action: edit) {
                    Image(systemName: saved.comment.isEmpty ? "square.and.pencil" : "text.bubble.fill")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(saved.comment.isEmpty ? Color.secondary : ReaderPalette.action)
                .help(saved.comment.isEmpty ? L("补一句（仅本机）", "Add a private comment") : saved.comment)
                .accessibilityLabel(L("编辑反馈说明", "Edit feedback comment"))
                .popover(isPresented: $form.presented) { editor(saved) }
            }
        }
        .font(.system(size: 12))
        .fixedSize()
    }

    private func edit() {
        form.comment = saved?.comment ?? ""
        form.presented = true
    }

    private func ratingButton(_ rating: AnswerFeedbackRating) -> some View {
        let selected = saved?.rating == rating
        return Button {
            if selected && saved?.comment.isEmpty == false {
                edit()
            } else {
                model.rateAnswer(answerID, rating: selected ? nil : rating, comment: saved?.comment ?? "")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: rating.icon + (selected ? ".fill" : ""))
                Text(rating.label)
            }
            .foregroundStyle(selected ? rating.color : Color.secondary)
            .padding(.horizontal, 5)
            .frame(height: 24)
            .background(selected ? rating.color.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(rating.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(selected ? L("再次点击可撤销或编辑反馈", "Click again to undo or edit")
                       : L("仅保存在本机，不发送给助手", "Saved locally. Never sent to the assistant."))
    }

    private func editor(_ feedback: AnswerFeedback) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(feedback.rating.label, systemImage: feedback.rating.icon)
                .font(.headline)
            TextField(feedback.rating == .helpful
                      ? L("哪一步帮到了你？", "Which step helped?")
                      : L("还卡在哪一步？", "Where are you stuck?"),
                      text: $form.comment, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
                .focused($writing)
            HStack {
                Text(L("仅保存在本机", "Stored locally"))
                Spacer()
                Text("\(form.comment.count)/500").foregroundStyle(form.comment.count > 500 ? Color.red : .secondary)
            }
            .foregroundStyle(.secondary)
            .font(.caption)
            HStack {
                Button(L("撤销反馈", "Remove rating"), role: .destructive) {
                    if model.rateAnswer(answerID, rating: nil, comment: "") { form.presented = false }
                }
                Spacer()
                Button(L("取消", "Cancel")) { form.presented = false }.keyboardShortcut(.cancelAction)
                Button(L("保存", "Save")) {
                    if model.rateAnswer(answerID, rating: feedback.rating, comment: form.comment) { form.presented = false }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(form.comment.count > 500)
            }
        }
        .padding(14)
        .frame(width: 310)
        .onAppear { writing = true }
    }
}

/// Keep reader-authored feedback distinct from the assistant's follow-up signals.
struct AnswerFeedbackReview: View {
    @ObservedObject var model: AppModel
    @StateObject private var form = FeedbackForm()

    var body: some View {
        let entries = model.answerFeedback.values.sorted { $0.updatedAt > $1.updatedAt }
        let helpful = entries.filter { $0.rating == .helpful }.count
        Button { form.presented = true } label: {
            HStack(spacing: 8) {
                Text(L("我的反馈", "My feedback")).font(InspectorText.section)
                Spacer(minLength: 0)
                Label(String(helpful), systemImage: AnswerFeedbackRating.helpful.icon)
                    .foregroundStyle(AnswerFeedbackRating.helpful.color)
                    .help(AnswerFeedbackRating.helpful.label)
                Label(String(entries.count - helpful), systemImage: AnswerFeedbackRating.blocked.icon)
                    .foregroundStyle(AnswerFeedbackRating.blocked.color)
                    .help(AnswerFeedbackRating.blocked.label)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $form.presented) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("本文的反馈", "Feedback on this paper")).font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(entries, id: \.answerID) { entry in
                            if let answer = model.discussion.first(where: { $0.id == entry.answerID }) {
                                Button {
                                    form.presented = false
                                    model.clearCitationMarks()
                                    model.goalDiscussionNavigationID = answer.id
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Label(entry.rating.label, systemImage: entry.rating.icon)
                                                .foregroundStyle(entry.rating.color)
                                            Spacer()
                                            Text(entry.updatedAt, style: .date).foregroundStyle(.secondary)
                                        }.font(.caption)
                                        if !entry.comment.isEmpty { Text(entry.comment).lineLimit(3) }
                                        Text(String(answer.text.prefix(150))).lineLimit(2).foregroundStyle(.secondary)
                                    }
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(L("回到这条回答", "Return to this answer"))
                                Divider()
                            }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            .padding(14)
            .frame(width: 340)
        }
    }
}
