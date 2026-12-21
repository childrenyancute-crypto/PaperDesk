import Foundation
import PDFKit
import PaperDeskCore

struct ImportedReferencePaper {
    let paper: Paper
    let project: URL
    let proposalID: String?
    let goalID: String?
    let reused: Bool
}

struct ReferencePaperImport {
    let sourcePaper: Paper
    let reference: PaperReference
    let passage: ContextSnapshot
    let url: URL
    let goalTitle: String
    let goalReason: String
    let completion: String
    let clientName: String?

    static func downloadURL(explicit: String?, reference: PaperReference) throws -> URL {
        if let explicit {
            guard let url = URL(string: explicit), url.scheme?.lowercased() == "https",
                  url.host?.isEmpty == false, url.user == nil, url.password == nil else {
                throw PaperDeskError.invalid(L("请提供可直接下载的公开 HTTPS PDF 链接。",
                                               "Provide a public, direct HTTPS PDF URL."))
            }
            return url
        }
        if let identifier = reference.arxivID?.trimmingCharacters(in: .whitespacesAndNewlines),
           identifier.range(of: #"^(?:\d{4}\.\d{4,5}|[A-Za-z][A-Za-z0-9.-]*/\d{7})(?:v[1-9]\d*)?$"#,
                            options: .regularExpression) != nil,
           let url = URL(string: "https://arxiv.org/pdf/" + identifier) {
            return url
        }
        if let direct = reference.url, let url = URL(string: direct), url.pathExtension.lowercased() == "pdf" {
            return try downloadURL(explicit: direct, reference: reference)
        }
        throw PaperDeskError.missing(L("请先查找与这条参考文献相符的公开 PDF 下载地址。",
                                       "Find a public PDF download URL that matches this reference."))
    }

    static func compact(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    func matchesDownloadedPaper(_ document: PDFDocument) -> Bool {
        guard let title = reference.title else { return false }
        let expected = Self.compact(title)
        guard !expected.isEmpty else { return false }
        if let metadata = document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String,
           Self.compact(metadata) == expected {
            return true
        }
        let firstPage = document.page(at: 0)?.string ?? ""
        let opening = firstPage.split(whereSeparator: \.isNewline).prefix(28).joined(separator: " ")
        return expected.count >= 8 && Self.compact(opening).contains(expected)
    }
}

extension AppModel {
    private func referenceImportRecords(sourcePaper: Paper, referenceID: String)
        -> (paper: Paper, proposalID: String?, goalID: String?)? {
        func matches(_ origin: ReadingGoalReferenceOrigin?) -> Bool {
            origin?.source.paperID == sourcePaper.id && origin?.source.documentHash == sourcePaper.fileHash
                && origin?.referenceID == referenceID
        }
        if let goal = goalSessions.first(where: { matches($0.referenceOrigin) }),
           let paper = try? store.paper(id: goal.source.paperID), paper.fileHash == goal.source.documentHash {
            return (paper, nil, goal.id)
        }
        if let draft = readingGoalProposals.values.first(where: {
            $0.status == .pending && matches($0.proposal.referenceOrigin)
        })?.proposal,
           let paper = try? store.paper(id: draft.source.paperID), paper.fileHash == draft.source.documentHash {
            return (paper, draft.id, nil)
        }
        return nil
    }

    func importedTarget(for reference: PaperReference) -> Paper? {
        guard let source = try? store.paper(id: reference.paperID) else { return nil }
        return referenceImportRecords(sourcePaper: source, referenceID: reference.id)?.paper
    }

    func existingReferenceImport(sourcePaper: Paper, referenceID: String) throws -> ImportedReferencePaper? {
        guard let existing = referenceImportRecords(sourcePaper: sourcePaper, referenceID: referenceID) else {
            return nil
        }
        return ImportedReferencePaper(paper: existing.paper, project: try referenceImportProject(for: existing.paper),
                                      proposalID: existing.proposalID, goalID: existing.goalID, reused: true)
    }

    func finishReferenceImport(_ request: ReferencePaperImport, pdfURL: URL) throws -> ImportedReferencePaper {
        let current = try store.paper(id: request.sourcePaper.id)
        guard current.fileHash == request.sourcePaper.fileHash,
              let reference = try store.reference(id: request.reference.id), reference.paperID == current.id,
              reference.label == request.reference.label,
              ReferencePaperImport.compact(reference.title ?? "") == ReferencePaperImport.compact(request.reference.title ?? "") else {
            throw PaperDeskError.conflict(L("下载期间引用记录或来源 PDF 已变化，请重新发起导入。",
                                            "The reference or source PDF changed during download. Start the import again."))
        }
        if let existing = try existingReferenceImport(sourcePaper: current, referenceID: request.reference.id) {
            return existing
        }
        guard let document = PDFDocument(url: pdfURL), !document.isLocked, document.pageCount > 0 else {
            throw PaperDeskError.invalid(L("下载的文件无法作为 PDF 阅读。", "The downloaded file could not be opened as a PDF."))
        }
        guard request.matchesDownloadedPaper(document), let title = request.reference.title else {
            throw PaperDeskError.conflict(L("下载的 PDF 首页与参考文献标题未能核对，请换一个公开 PDF 链接。",
                                            "The reference title could not be matched on the PDF's first page. Try another public PDF URL."))
        }

        let knownIDs = Set(try store.papers().map(\.id))
        let target = try store.importPDF(from: pdfURL, title: title, pageCount: document.pageCount)
        guard target.id != current.id else {
            throw PaperDeskError.conflict(L("这个链接下载的是当前论文。请提供被引用文献的 PDF。",
                                            "This link downloads the source paper. Provide the cited work's PDF."))
        }
        refreshLibrary()
        let project = try referenceImportProject(for: target)
        let context: ContextSnapshot
        if let existing = try store.context(id: request.passage.id) {
            context = existing
        } else {
            context = try store.saveContext(request.passage)
        }
        let citingSource = ReadingGoalSource(paperID: current.id, documentHash: current.fileHash,
            pageIndex: context.pageIndex, contextID: context.id)
        let origin = ReadingGoalReferenceOrigin(source: citingSource, paperTitle: current.title,
            referenceID: request.reference.id, referenceLabel: request.reference.displayLabel)
        let targetSource = ReadingGoalSource(paperID: target.id, documentHash: target.fileHash, pageIndex: 0)
        let option = ReadingGoalProposalOption(title: request.goalTitle, reason: request.goalReason,
                                               completion: request.completion)
        let suggestedMotivation = L("追读《\(current.title)》正文中引用 [\(origin.referenceLabel)] 的内容。",
                                    "Follow reference [\(origin.referenceLabel)] from \(current.title).")
        let savedMotivation = try store.readingMotivation(paperID: target.id)
        let isFirstMainGoal = !goalSessions.contains { $0.source.paperID == target.id }
            && pendingOverallReadingProposals(paperID: target.id).isEmpty
            && (savedMotivation == nil || savedMotivation == suggestedMotivation)
        if isFirstMainGoal && savedMotivation == nil {
            try store.setReadingMotivation(suggestedMotivation, paperID: target.id)
        }
        let draft = ReadingGoalProposal(id: UUID().uuidString, paperTitle: target.title, clientName: request.clientName,
            options: [option], source: targetSource, scope: .overall,
            motivation: isFirstMainGoal ? suggestedMotivation : nil, referenceOrigin: origin)
        let record = try submitReadingGoalProposal(draft)
        scheduleReferenceIndexing(for: target)
        return ImportedReferencePaper(paper: target, project: project, proposalID: record.proposal.id,
                                      goalID: nil, reused: knownIDs.contains(target.id))
    }

    private func referenceImportProject(for paper: Paper) throws -> URL {
        guard let project = synchronizeProjectFiles(paperID: paper.id, createIfMissing: true) else {
            throw PaperDeskError.missing(L("PDF 已在资料库，但项目创建失败。请检查项目文件夹后重试。",
                                           "The PDF is in the library, but the project could not be created. Check the project folder and retry."))
        }
        return project
    }
}
