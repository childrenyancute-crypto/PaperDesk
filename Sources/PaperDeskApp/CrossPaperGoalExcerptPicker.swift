import SwiftUI
import PaperDeskCore

@MainActor
private final class CrossPaperGoalExcerptPickerState: ObservableObject {
    @Published var sourcePapers: [Paper] = []
    @Published var source: Paper?
    @Published var candidates: [CrossPaperGoalExcerpt] = []
    @Published var search = ""
    @Published var error: String?
    @Published var attachedIDs: Set<String> = []

    var filteredPapers: [Paper] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sourcePapers }
        return sourcePapers.filter { paper in
            paper.title.localizedCaseInsensitiveContains(query)
                || (paper.projectCode?.localizedCaseInsensitiveContains(query) ?? false)
                || paper.effectiveProjectName.localizedCaseInsensitiveContains(query)
        }
    }
}

/// A deliberately narrow picker for adding source passages to one pending
/// main-goal generation. It only exposes selections already marked by the
/// reader in another paper and never reads additional PDF pages.
struct CrossPaperGoalExcerptPicker: View {
    @ObservedObject var model: AppModel
    let target: Paper
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state = CrossPaperGoalExcerptPickerState()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("附上其他文献摘录", "Attach an excerpt from another paper"))
                        .font(InspectorText.title)
                    Text(L("目标文献：\(target.projectCode.map { "\($0) · " } ?? "")\(target.title)",
                           "Target paper: \(target.projectCode.map { "\($0) · " } ?? "")\(target.title)"))
                        .font(InspectorText.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(L("完成", "Done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
            }

            Text(L("最多可附 4 段已标记的文字。生成这篇文献的主目标时，AI 会收到选中的原文和出处。确认主目标或退出应用后，摘录不再共享。",
                   "Attach up to four marked text passages. The AI receives the selected text and its source when drafting this paper's main goal. Sharing ends when you confirm the goal or quit."))
                .font(InspectorText.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = state.error, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(InspectorText.detail)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if state.source == nil {
                sourceList
            } else {
                excerptList
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 390)
        .background(ReaderPalette.inspector)
        .onAppear { reloadSources() }
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(L("搜索项目或文献标题", "Search project or paper title"), text: $state.search)
                .textFieldStyle(.roundedBorder)
            if state.filteredPapers.isEmpty {
                ContentUnavailableView {
                    Label(L("没有可选择的其他文献", "No other paper is available"), systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(L("先在资料库中打开并标记另一篇文献的原文。",
                           "Open another paper in the library and mark its source passage first."))
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(state.filteredPapers) { paper in
                            Button {
                                loadSource(paper)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .foregroundStyle(ReaderPalette.action)
                                    Text([paper.projectCode, paper.title].compactMap { $0 }.joined(separator: " · "))
                                        .font(InspectorText.labelStrong)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                                .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L("选择文献 \(paper.title)", "Choose paper \(paper.title)"))
                        }
                    }
                }
            }
        }
    }

    private var excerptList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    state.source = nil
                    state.candidates = []
                    state.error = nil
                } label: {
                    Label(L("换一篇文献", "Choose another paper"), systemImage: "chevron.left")
                }
                .buttonStyle(.link)
                Spacer(minLength: 8)
                if let source = state.source {
                    Text([source.projectCode, source.title].compactMap { $0 }.joined(separator: " · "))
                        .font(InspectorText.labelStrong)
                        .lineLimit(1)
                }
            }
            if state.candidates.isEmpty {
                ContentUnavailableView {
                    Label(L("这篇文献没有可附上的标记摘录", "No attachable marked excerpts"), systemImage: "text.badge.xmark")
                } description: {
                    Text(L("在来源论文里用鼠标选中文字后再试。每段最多 3,000 字。",
                           "Select text in the source PDF and try again. Each passage can contain up to 3,000 characters."))
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(state.candidates) { excerpt in
                            excerptRow(excerpt)
                        }
                    }
                }
            }
        }
    }

    private func excerptRow(_ excerpt: CrossPaperGoalExcerpt) -> some View {
        let attached = state.attachedIDs.contains(excerpt.id)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L("选区 \(excerpt.selection.label) · PDF 第 \(excerpt.pageDescription) 页",
                       "Selection \(excerpt.selection.label) · PDF page \(excerpt.pageDescription)"))
                    .font(InspectorText.labelStrong)
                Spacer(minLength: 6)
                Button {
                    do {
                        try model.attachGoalExcerpt(excerpt, to: target)
                        state.attachedIDs.insert(excerpt.id)
                        state.error = nil
                    } catch {
                        state.error = error.localizedDescription
                    }
                } label: {
                    Label(attached ? L("已附上", "Attached") : L("附上", "Attach"),
                          systemImage: attached ? "checkmark.circle.fill" : "plus.circle")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(attached || model.readingGoalPlanning)
                .accessibilityLabel(attached
                                    ? L("已附上第\(excerpt.pageDescription)页摘录", "Page \(excerpt.pageDescription) excerpt attached")
                                    : L("附上第\(excerpt.pageDescription)页摘录", "Attach page \(excerpt.pageDescription) excerpt"))
            }
            DisclosureGroup {
                Text(excerpt.text)
                    .font(InspectorText.detail)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            } label: {
                Text(excerpt.text)
                    .lineLimit(2)
                    .help(L("展开预览整段原文", "Expand to preview the entire excerpt"))
            }
            .font(InspectorText.detail)
            .foregroundStyle(.secondary)
        }
        .padding(9)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(ReaderPalette.divider, lineWidth: 0.5) }
    }

    private func reloadSources() {
        state.sourcePapers = model.papers
            .filter { $0.id != target.id }
            .sorted { ($0.projectNumber ?? Int.max, $0.title) < ($1.projectNumber ?? Int.max, $1.title) }
        state.attachedIDs = Set(model.goalExcerptGrants(for: target).map(\.id))
    }

    private func loadSource(_ paper: Paper) {
        state.source = paper
        state.error = nil
        do {
            state.candidates = try model.attachedGoalExcerptCandidates(from: paper, to: target)
        } catch {
            state.candidates = []
            state.error = error.localizedDescription
        }
    }
}
