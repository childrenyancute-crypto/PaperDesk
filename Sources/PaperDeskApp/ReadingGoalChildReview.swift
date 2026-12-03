import SwiftUI

@MainActor
private final class ReadingGoalChildReviewState: ObservableObject {
    let options: [ReadingGoalProposalOption]
    let supportsMultiple: Bool
    @Published var selected: Set<Int>
    @Published var focused: Int
    @Published var title: String
    @Published var understanding = ""
    @Published var recordsUnderstanding = false
    @Published var error: String?

    private var titles: [Int: String]

    init(proposal: ReadingGoalProposal, optionIndex: Int) {
        let options = proposal.options
        let index = options.indices.contains(optionIndex) ? optionIndex : 0
        self.options = options
        supportsMultiple = proposal.supportsMultiple
        titles = Dictionary(uniqueKeysWithValues: options.indices.map { ($0, options[$0].title) })
        focused = index
        selected = options.isEmpty ? [] : [index]
        title = options.indices.contains(index) ? options[index].title : ""
    }

    func focus(_ index: Int) {
        guard options.indices.contains(index), index != focused else { return }
        titles[focused] = title
        if supportsMultiple {
            selected.insert(index)
        } else {
            selected = [index]
        }
        focused = index
        title = titles[index] ?? options[index].title
        understanding = ""
        error = nil
    }

    func toggle(_ index: Int) {
        guard selected.contains(index) else {
            selected.insert(index)
            return
        }
        guard selected.count > 1 else { return }
        selected.remove(index)
        if focused == index, let first = selected.min() { focus(first) }
    }

    var selections: [ReadingGoalProposalSelection] {
        selected.sorted().compactMap { index in
            let value = (index == focused ? title : titles[index] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            let understanding = recordsUnderstanding && index == focused
                ? understanding.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            return ReadingGoalProposalSelection(optionIndex: index, title: value, understanding: understanding)
        }
    }

    var canConfirm: Bool {
        let candidates = selections
        return !candidates.isEmpty && candidates.count == selected.count
            && candidates.allSatisfy { $0.understanding?.isEmpty != true }
    }
}

@MainActor
struct ReadingGoalChildReview<Details: View>: View {
    private let optionIndex: Int
    private let onFocus: (Int) -> Void
    private let onConfirm: ([ReadingGoalProposalSelection], Int) throws -> Void
    private let onCancel: () -> Void
    private let details: (ReadingGoalProposalOption) -> Details
    @StateObject private var form: ReadingGoalChildReviewState

    init(proposal: ReadingGoalProposal, optionIndex: Int, onFocus: @escaping (Int) -> Void,
         onConfirm: @escaping ([ReadingGoalProposalSelection], Int) throws -> Void,
         onCancel: @escaping () -> Void,
         @ViewBuilder details: @escaping (ReadingGoalProposalOption) -> Details) {
        self.optionIndex = optionIndex
        self.onFocus = onFocus
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        self.details = details
        _form = StateObject(wrappedValue: ReadingGoalChildReviewState(proposal: proposal, optionIndex: optionIndex))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(L("待确认的子目标", "Pending sub-goal"), systemImage: "clock")
                .font(InspectorText.section)
            if form.supportsMultiple && form.options.count > 1 {
                candidateSelection
            }
            TextField(L("子目标名称", "Sub-goal title"), text: $form.title, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...4)
            if let option = currentOption, let completion = option.completion,
               !completion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("完成标准", "Completion criteria")).font(InspectorText.detailStrong)
                    Text(completion).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            DisclosureGroup(L("同时记录理解", "Also record understanding"), isExpanded: $form.recordsUnderstanding) {
                TextField(L("用自己的话写下一句理解", "Write your understanding in your own words"),
                          text: $form.understanding, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                    .padding(.top, 5)
            }
            if let error = form.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(InspectorText.detail)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
            if let option = currentOption {
                details(option).id(form.focused)
            }
        }
        .onChange(of: optionIndex) { _, index in form.focus(index) }
        .onChange(of: form.focused) { _, index in onFocus(index) }
        .accessibilityIdentifier("reading-goal-child-review")
    }

    private var currentOption: ReadingGoalProposalOption? {
        form.options.indices.contains(form.focused) ? form.options[form.focused] : nil
    }

    private var candidateSelection: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(form.options.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Toggle(isOn: Binding(get: { form.selected.contains(index) },
                                         set: { _ in form.toggle(index) })) {
                        Text(form.options[index].title)
                            .font(InspectorText.detail)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(form.selected == [index])
                    Spacer(minLength: 0)
                    Button {
                        form.focus(index)
                    } label: {
                        Image(systemName: form.focused == index ? "pencil.circle.fill" : "pencil.circle")
                            .foregroundStyle(form.focused == index ? ReaderPalette.action : .secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("编辑 \(form.options[index].title)", "Edit \(form.options[index].title)"))
                }
            }
        }
    }

    private var actions: some View {
        HStack {
            Button(L("跳过", "Skip"), action: onCancel)
            Spacer()
            Button(form.recordsUnderstanding ? L("确认并标为已理解", "Confirm as understood") : L("确认并进入", "Confirm and enter")) {
                guard form.canConfirm else { return }
                do {
                    try onConfirm(form.selections, form.focused)
                } catch {
                    form.error = error.localizedDescription
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!form.canConfirm)
        }
        .controlSize(.small)
    }
}
