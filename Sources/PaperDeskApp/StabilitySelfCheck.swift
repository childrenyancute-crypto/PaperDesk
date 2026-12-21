import AppKit
import Darwin
import Foundation
import PDFKit
import SwiftUI
import PaperDeskCore
import PaperDeskStorage

/// A bounded, repeatable smoke test for the long-lived reader paths.
///
/// This intentionally creates a fresh temporary library for every cycle. A
/// cycle opens a synthetic PDF, writes the durable reading state, renders the
/// same mixed Markdown/LaTeX source used by the notes UI, reopens the store,
/// and removes the cycle directory after the model and view have gone away.
/// It therefore catches stale state and resources that survive a paper switch
/// without touching the user's library.
@MainActor
private enum PaperDeskStabilityProbe {
    static let defaultCycles = 8
    static let maximumCycles = 256
    static let defaultGrowthLimit = 64 * 1024 * 1024

    static var cycles: Int {
        let raw = ProcessInfo.processInfo.environment["PAPERDESK_STABILITY_CYCLES"]
        return min(max(Int(raw ?? "") ?? defaultCycles, 3), maximumCycles)
    }

    static var growthLimit: UInt64 {
        let raw = ProcessInfo.processInfo.environment["PAPERDESK_STABILITY_MAX_GROWTH_MB"]
        let megabytes = UInt64(raw ?? "") ?? UInt64(defaultGrowthLimit / (1024 * 1024))
        return min(max(megabytes, 32), 4096) * 1024 * 1024
    }

    static let renderedSource = #"""
    ### Stability check

    - **Inline** energy $E=mc^2$ and momentum \(p\).
    - Display relation

    $$E^2 = p^2 c^2 + m^2 c^4$$

    | case | value |
    | --- | --- |
    | rest | $mc^2$ |
    | photon | $pc$ |
    """#

    static func residentBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.resident_size)
    }

    static func runCycle(index: Int, source: URL, parent: URL) throws {
        let cycleDirectory = parent.appendingPathComponent("cycle-\(index)", isDirectory: true)
        try FileManager.default.createDirectory(at: cycleDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cycleDirectory) }

        let libraryURL = cycleDirectory.appendingPathComponent("library", isDirectory: true)
        let preferencesName = "paperdesk.stability.\(UUID().uuidString)"
        guard let preferences = UserDefaults(suiteName: preferencesName) else {
            throw PaperDeskError.invalid("稳定性自检无法创建隔离设置。")
        }
        defer { preferences.removePersistentDomain(forName: preferencesName) }

        let model = try AppModel(store: LibraryStore(rootURL: libraryURL), preferences: preferences)
        model.openPDF(url: source)
        model.cancelProjectNamePrompt()
        guard let paper = model.selectedPaper, let document = model.document,
              document.pageCount == 3,
              let selection = document.findString("Hermitian operator", withOptions: .caseInsensitive).first else {
            throw PaperDeskError.invalid("稳定性自检无法打开合成 PDF。")
        }

        model.captureSelection(selection, document: document)
        guard let context = model.context else {
            throw PaperDeskError.invalid("稳定性自检未能保存文本选区。")
        }
        model.setReadingGoal("循环 \(index) 的阅读目标：核对时间演化公式。")
        model.recordDisplayedPage(index % document.pageCount)

        let note = ReadingNote(paperID: paper.id, contextID: context.id,
                               pageIndex: context.pageIndex, pageLabel: context.pageLabel,
                               quote: context.text, content: renderedSource,
                               source: "human", status: "accepted", kind: "note")
        _ = try model.store.insertNote(note)
        model.refreshNotes()
        guard model.notes.contains(where: { $0.content == renderedSource }) else {
            throw PaperDeskError.invalid("稳定性自检未能保存笔记。")
        }

        let question = PaperChatMessage(role: .user, text: "稳定性自检问题 \(index)")
        let answer = PaperChatMessage(role: .assistant, text: renderedSource)
        var session = try model.store.chatSession(paperID: paper.id)
        guard !session.readingInstructions.isEmpty else { throw PaperDeskError.invalid("阅读目标未保存。") }
        session.messages = [question, answer]
        try model.store.saveChatSession(session, paperID: paper.id)
        model.refreshDiscussion()
        let reopened = try LibraryStore(rootURL: libraryURL)
        let saved = try reopened.chatSession(paperID: paper.id)
        guard saved.readingInstructions == session.readingInstructions,
              saved.messages.map(\.text) == [question.text, answer.text],
              try reopened.notes(paperID: paper.id).first?.content == renderedSource else {
            throw PaperDeskError.invalid("稳定性自检未能保存对话。")
        }
        guard try reopened.readingState(paperID: paper.id).pageIndex == index % document.pageCount else {
            throw PaperDeskError.invalid("稳定性自检未能保存阅读位置。")
        }

        let host = NSHostingView(rootView: LatexText(source: renderedSource,
                                                   bodyFont: InspectorText.bodyNSFont,
                                                   rendersAnswerMarkdown: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        host.layoutSubtreeIfNeeded()
        let text = renderedText(in: host)
        // Display math has a separate view. Count the two inline and two table attachments.
        guard text.contains("Stability check"), text.contains("photon"),
              text.filter({ $0 == "\u{FFFC}" }).count == 4 else {
            throw PaperDeskError.invalid("稳定性自检未能排版 Markdown、表格或公式。\(text.debugDescription)")
        }
    }

    static func renderedText(in view: NSView) -> String {
        if let textView = view as? LatexTextView { return textView.string }
        return view.subviews.map { renderedText(in: $0) }.joined()
    }
}

@MainActor
extension ReaderSelfCheck {
    /// Runs a bounded endurance check. Set `PAPERDESK_STABILITY_CYCLES` to
    /// increase the number of cycles and `PAPERDESK_STABILITY_MAX_GROWTH_MB`
    /// to change the conservative resident-memory growth limit.
    static func checkStability() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperdesk-stability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("stability-source.pdf")
        try SamplePDF.create(at: source)
        let cycles = PaperDeskStabilityProbe.cycles
        var samples: [UInt64] = []
        samples.reserveCapacity(cycles)

        for index in 0..<cycles {
            try autoreleasepool(invoking: {
                try PaperDeskStabilityProbe.runCycle(index: index, source: source, parent: directory)
            })
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if let resident = PaperDeskStabilityProbe.residentBytes() { samples.append(resident) }
        }

        guard samples.count == cycles else {
            throw PaperDeskError.invalid("稳定性自检无法读取进程内存样本。")
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw PaperDeskError.invalid("稳定性自检提前删除了合成 PDF。")
        }

        if samples.count >= 6 {
            let early = samples[2..<4].reduce(UInt64.zero, +) / 2
            let late = samples[(samples.count - 2)..<samples.count].reduce(UInt64.zero, +) / 2
            let growth = late > early ? late - early : 0
            guard growth <= PaperDeskStabilityProbe.growthLimit else {
                let growthMB = growth / (1024 * 1024)
                let limitMB = PaperDeskStabilityProbe.growthLimit / (1024 * 1024)
                throw PaperDeskError.invalid("稳定性自检发现常驻内存持续增长（约 \(growthMB) MB，限制 \(limitMB) MB）。")
            }
        }

        let firstMB = samples.first.map { $0 / (1024 * 1024) } ?? 0
        let lastMB = samples.last.map { $0 / (1024 * 1024) } ?? 0
        print("PASS: stability endurance completed \(cycles) isolated cycles, resident memory \(firstMB)→\(lastMB) MB")
    }
}
