import AppKit
import SwiftUI
import PaperDeskCore

struct NoteModePicker: View {
    @Binding var isEditing: Bool

    var body: some View {
        Picker(L("笔记显示方式", "Note view"), selection: $isEditing) {
            Text(L("预览", "Preview")).tag(false)
            Text(L("编辑", "Edit")).tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .fixedSize()
    }
}

/// Render the draft directly. Switching modes never writes formatted text
/// or math attachments back to the note.
struct NoteBody: View {
    @Binding var text: String
    let isEditing: Bool

    var body: some View {
        Group {
            if isEditing {
                TextEditor(text: $text)
                    .font(InspectorText.editable)
                    .scrollContentBackground(.hidden)
                    .padding(6)
            } else {
                ScrollView {
                    LatexText(source: text, showsReferenceLinks: true, rendersAnswerMarkdown: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(ReaderPalette.divider, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }
}

struct NoteSummary: View {
    let text: String
    let fontSize: CGFloat
    let lines: Int

    var body: some View {
        LatexText(source: text, bodyFont: InspectorText.serifNS(fontSize), maxLines: lines,
                  showsReferenceLinks: true, allowsSelection: false,
                  rendersAnswerMarkdown: true, compactPreview: true)
            .fixedSize(horizontal: false, vertical: true)
            .allowsHitTesting(false)
    }
}

/// Browses every note the reader has for the current paper. Accepted notes,
/// AI drafts and original-excerpt drafts share one list so the project card can
/// expose a single 笔记 entry without disturbing the conversation panel.
struct PaperNotesSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = PaperNotesSheetState()

    private var notes: [ReadingNote] { model.notes }

    /// Keep a deleted note visible while its local draft is still recoverable.
    /// The snapshot is display-only. Saves always look up the current note in
    /// `model.notes` and therefore cannot recreate or overwrite a deleted row.
    private var visibleNotes: [ReadingNote] {
        var result = notes
        let storedIDs = Set(notes.map(\.id))
        for id in form.dirtyNoteIDs where !storedIDs.contains(id) {
            guard let snapshot = form.snapshots[id], let draft = form.drafts[id] else { continue }
            var local = snapshot
            local.content = draft
            result.append(local)
        }
        return result
    }

    private var filteredNotes: [ReadingNote] {
        let matched = visibleNotes.filter { note in
            switch form.filter {
            case .all: return true
            case .draft: return note.status == "draft"
            case .accepted: return note.status == "accepted"
            }
        }
        return matched.sorted { lhs, rhs in
            if lhs.pageIndex != rhs.pageIndex { return lhs.pageIndex < rhs.pageIndex }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
    }

    private var selectedNote: ReadingNote? {
        guard let id = form.selectedNoteID else { return nil }
        return visibleNotes.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                noteList
                Divider()
                noteDetail
            }
        }
        .frame(width: 780, height: 540)
        .font(InspectorText.body)
        .interactiveDismissDisabled(!form.dirtyNoteIDs.isEmpty)
        .onAppear {
            model.refreshNotes()
            selectFirstIfNeeded()
        }
        .onChange(of: form.filter) { _, _ in
            selectFirstIfNeeded()
        }
        .onChange(of: form.selectedNoteID) { _, _ in
            form.isEditing = false
        }
        .onChange(of: model.notes) { _, updatedNotes in
            form.reconcile(updatedNotes)
            selectFirstIfNeeded()
        }
        .confirmationDialog(
            L("有未保存的笔记修改", "You have unsaved note changes"),
            isPresented: $form.showCloseConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("保存并关闭", "Save and close")) { saveAllAndClose() }
            Button(L("放弃修改并关闭", "Discard changes and close"), role: .destructive) {
                form.discardAll()
                dismiss()
            }
            Button(L("继续编辑", "Keep editing"), role: .cancel) {}
        } message: {
            Text(L("关闭前请选择如何处理未保存的笔记。", "Choose what to do with your unsaved note changes before closing."))
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label(L("笔记", "Notes"), systemImage: "note.text")
                .font(InspectorText.title)
            if let paper = model.selectedPaper {
                Text(paper.title)
                    .font(InspectorText.detail)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Picker(L("筛选", "Filter"), selection: $form.filter) {
                ForEach(PaperNotesSheetState.Filter.allCases, id: \.self) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Button(L("关闭", "Close")) { closeSheet() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(14)
    }

    @ViewBuilder
    private var noteList: some View {
        if filteredNotes.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("还没有笔记", "No notes yet"))
                    .font(InspectorText.section)
                Text(L("焦点批注和 AI 写入的笔记会显示在这里。", "Focus annotations and notes written by AI clients appear here."))
                    .font(InspectorText.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 260, alignment: .topLeading)
            .padding(14)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(filteredNotes) { note in
                        noteRow(note)
                    }
                }
                .padding(8)
            }
            .frame(width: 260)
        }
    }

    private func noteRow(_ note: ReadingNote) -> some View {
        Button {
            form.errorMessage = nil
            form.selectedNoteID = note.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(kindLabel(note))
                        .font(InspectorText.detailStrong)
                        .foregroundStyle(sourceColor(note))
                    Text(L("第 \(note.pageIndex + 1) 页", "Page \(note.pageIndex + 1)"))
                        .font(InspectorText.detail)
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    if form.drafts[note.id] != nil {
                        Image(systemName: "pencil")
                            .accessibilityLabel(L("未保存", "Unsaved"))
                            .foregroundStyle(.secondary)
                    }
                    if note.status == "draft" {
                        Text(L("待审核", "Pending review"))
                            .font(InspectorText.detail)
                            .foregroundStyle(.orange)
                    }
                }
                NoteSummary(text: form.drafts[note.id] ?? note.content, fontSize: 14, lines: 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(form.selectedNoteID == note.id ? ReaderPalette.softAction : ReaderPalette.surface,
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(form.selectedNoteID == note.id ? ReaderPalette.action : ReaderPalette.divider,
                            lineWidth: form.selectedNoteID == note.id ? 1 : 0.5)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var noteDetail: some View {
        if let note = selectedNote {
            let draft = form.draft(for: note)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(kindLabel(note))
                        .font(InspectorText.section)
                        .foregroundStyle(sourceColor(note))
                    Text(L("第 \(note.pageIndex + 1) 页 · \(note.status == "draft" ? "待审核" : "已确认") · \(note.source == "ai" ? "AI" : "手动")", "Page \(note.pageIndex + 1) · \(note.status == "draft" ? "Pending review" : "Confirmed") · \(note.source == "ai" ? "AI" : "Manual")"))
                        .font(InspectorText.detail)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    NoteModePicker(isEditing: $form.isEditing)
                }
                if !note.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    LatexText(source: note.quote, bodyFont: InspectorText.serifNS(13),
                              maxLines: 3, compactPreview: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(0.75)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(ReaderPalette.divider, lineWidth: 0.5)
                        }
                }
                NoteBody(text: draft, isEditing: form.isEditing)
                    .id(note.id)
                    .frame(minHeight: 190, maxHeight: .infinity)
                if let error = form.errorMessage {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(InspectorText.detail)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let conflict = form.conflicts[note.id] {
                    VStack(alignment: .leading, spacing: 5) {
                        Label(conflict, systemImage: "exclamationmark.triangle")
                            .font(InspectorText.detail)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L("放弃本地修改并重新载入", "Discard local changes and reload")) {
                            form.clearDraft(note.id)
                            form.errorMessage = nil
                            selectFirstIfNeeded()
                        }
                        .buttonStyle(.borderless)
                        .font(InspectorText.detail)
                        Button(L("复制本地修改", "Copy local changes")) {
                            copyDraft(note.id)
                        }
                        .buttonStyle(.borderless)
                        .font(InspectorText.detail)
                    }
                }
                HStack {
                    Button(L("删除", "Delete"), role: .destructive) { delete(note) }
                        .buttonStyle(.borderless)
                        .disabled(form.conflicts[note.id] != nil)
                    Spacer(minLength: 0)
                    if form.drafts[note.id] != nil {
                        Text(L("未保存", "Unsaved"))
                            .font(InspectorText.detail)
                            .foregroundStyle(.secondary)
                    }
                    Button(L("保存", "Save")) { save(note, content: draft.wrappedValue) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(form.conflicts[note.id] != nil ||
                                  draft.wrappedValue == note.content ||
                                  draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
        } else {
            Text(L("选择左侧的一条笔记查看或编辑。", "Select a note on the left to view or edit it."))
                .font(InspectorText.body)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func selectFirstIfNeeded() {
        if !filteredNotes.contains(where: { $0.id == form.selectedNoteID }) {
            form.selectedNoteID = filteredNotes.first?.id
        }
    }

    private func save(_ note: ReadingNote, content: String) {
        form.errorMessage = nil
        guard form.conflicts[note.id] == nil else { return }
        guard let current = model.notes.first(where: { $0.id == note.id }) else {
            form.errorMessage = L("这条笔记已被删除，无法保存本地修改。", "This note was deleted and the local changes cannot be saved.")
            return
        }
        let snapshot = form.snapshot(for: current)
        guard model.updateNote(snapshot, content: content) else {
            let failure = model.errorMessage ?? L("笔记保存失败，请稍后重试。", "The note could not be saved. Try again later.")
            model.refreshNotes()
            form.reconcile(model.notes)
            form.errorMessage = failure
            return
        }
        model.statusMessage = L("笔记已更新。", "Note updated.")
        form.clearDraft(note.id)
        form.isEditing = false
    }

    private func saveAllAndClose() {
        form.errorMessage = nil
        model.refreshNotes()
        form.reconcile(model.notes)
        let ids = form.dirtyNoteIDs
        for id in ids {
            if let note = model.notes.first(where: { $0.id == id }),
               let content = form.drafts[id], form.conflicts[id] == nil {
                save(note, content: content)
            }
            if form.drafts[id] != nil {
                form.filter = .all
                form.selectedNoteID = id
                return
            }
        }
        dismiss()
    }

    private func closeSheet() {
        guard !form.dirtyNoteIDs.isEmpty else {
            dismiss()
            return
        }
        form.showCloseConfirmation = true
    }

    private func delete(_ note: ReadingNote) {
        form.errorMessage = nil
        guard form.conflicts[note.id] == nil else { return }
        guard model.deleteNote(note) else {
            form.errorMessage = model.errorMessage ?? L("删除失败，请稍后重试。", "The note could not be deleted. Try again later.")
            return
        }
        form.clearDraft(note.id)
        form.selectedNoteID = nil
        selectFirstIfNeeded()
    }

    private func copyDraft(_ id: String) {
        guard let draft = form.drafts[id] else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(draft, forType: .string)
        model.statusMessage = L("本地修改已复制。", "Local changes copied.")
    }

    private func kindLabel(_ note: ReadingNote) -> String {
        switch note.kind {
        case "annotation": return L("批注", "Annotation")
        case "excerpt": return L("原文摘录", "Excerpt")
        default: return L("笔记", "Note")
        }
    }

    private func sourceColor(_ note: ReadingNote) -> Color {
        note.source == "ai" ? ReaderPalette.action : ReaderPalette.focusManual
    }
}

final class PaperNotesSheetState: ObservableObject {
    enum Filter: String, CaseIterable {
        case all
        case draft
        case accepted

        var title: String {
            switch self {
            case .all: return L("全部", "All")
            case .draft: return L("待审核", "Pending")
            case .accepted: return L("已确认", "Confirmed")
            }
        }
    }

    @Published var filter: Filter = .all
    @Published var selectedNoteID: String?
    @Published var isEditing = false
    @Published var drafts: [String: String] = [:]
    @Published var snapshots: [String: ReadingNote] = [:]
    @Published var conflicts: [String: String] = [:]
    @Published var showCloseConfirmation = false
    @Published var errorMessage: String?

    func draft(for note: ReadingNote) -> Binding<String> {
        return Binding(get: { self.drafts[note.id] ?? note.content },
                       set: { value in
                           self.ensureSnapshot(for: note)
                           let base = self.snapshots[note.id]?.content ?? note.content
                           if value == base {
                               self.clearDraft(note.id)
                           } else {
                               self.drafts[note.id] = value
                           }
                       })
    }

    func snapshot(for note: ReadingNote) -> ReadingNote {
        ensureSnapshot(for: note)
        return snapshots[note.id] ?? note
    }

    func ensureSnapshot(for note: ReadingNote) {
        if snapshots[note.id] == nil {
            snapshots[note.id] = note
        }
    }

    func reconcile(_ updatedNotes: [ReadingNote]) {
        let current = Dictionary(uniqueKeysWithValues: updatedNotes.map { ($0.id, $0) })
        for (id, snapshot) in Array(snapshots) {
            guard drafts[id] != nil else {
                snapshots[id] = current[id]
                conflicts[id] = nil
                continue
            }
            guard let note = current[id] else {
                conflicts[id] = L("这条笔记已被其他操作删除。", "This note was deleted by another operation.")
                continue
            }
            if note.revision != snapshot.revision || note.content != snapshot.content {
                conflicts[id] = L("这条笔记已在其他地方更新。请重新载入后再保存。", "This note was updated elsewhere. Reload it before saving.")
            }
        }
    }

    var dirtyNoteIDs: [String] {
        drafts.keys.filter { id in
            guard let draft = drafts[id], let snapshot = snapshots[id] else { return false }
            return draft != snapshot.content
        }.sorted()
    }

    func clearDraft(_ id: String) {
        drafts[id] = nil
        snapshots[id] = nil
        conflicts[id] = nil
    }

    func discardAll() {
        drafts.removeAll()
        snapshots.removeAll()
        conflicts.removeAll()
    }
}

/// Edits the per-paper instructions that guide AI replies. The existing value
/// remains stored through the reading-goal API and mirrored to the paper project.
struct ReadingInstructionsSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = ReadingInstructionsSheetState()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label(L("给 AI 的阅读说明", "Instructions for AI"), systemImage: "text.alignleft")
                    .font(InspectorText.title)
                if let paper = model.selectedPaper {
                    Text(paper.title)
                        .font(InspectorText.detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            TextEditor(text: $form.draft)
                .font(InspectorText.editable)
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 180, maxHeight: 260)
                .background(ReaderPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(ReaderPalette.divider, lineWidth: 0.5)
                }
            if let error = form.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(InspectorText.detail)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text(L("留空可清除给 AI 的阅读说明", "Leave empty to clear the instructions for AI"))
                    .font(InspectorText.detail)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button(L("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("保存", "Save")) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.selectedPaper == nil)
            }
        }
        .padding(18)
        .frame(width: 560)
        .font(InspectorText.body)
        .onAppear { form.draft = model.readingGoal }
    }

    private func save() {
        guard model.selectedPaper != nil else {
            form.errorMessage = L("请先打开一篇文献。", "Open a paper first.")
            return
        }
        form.errorMessage = nil
        model.setReadingGoal(form.draft)
        if let error = model.errorMessage {
            form.errorMessage = error
        } else {
            dismiss()
        }
    }
}

private final class ReadingInstructionsSheetState: ObservableObject {
    @Published var draft = ""
    @Published var errorMessage: String?
}

