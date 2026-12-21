import CryptoKit
import Darwin
import Foundation
import SQLite3
import PaperDeskCore

/// One numbered citation created for a frozen reading snapshot.
public struct SnapshotCitation: Equatable, Sendable {
    public let number: Int
    public let context: ContextSnapshot

    public init(number: Int, context: ContextSnapshot) {
        self.number = number
        self.context = context
    }
}

/// The single-process, local library store used by the reader and the MCP bridge.
///
/// The store owns the database connection. Callers should serialize writes through
/// one instance (the application does this on its main model queue).
public final class LibraryStore {
    public let rootURL: URL

    private let databaseURL: URL
    private let pdfsURL: URL
    private let contextsURL: URL
    private var database: OpaquePointer?
    private let isoFormatter: ISO8601DateFormatter
    private let fileManager = FileManager.default
    private let maxContextImageBytes = 16 * 1024 * 1024
    private static let currentSchemaVersion = 13
    private var citationWriteImages: [URL]?

    public init(rootURL: URL) throws {
        self.rootURL = rootURL.standardizedFileURL
        self.databaseURL = self.rootURL.appendingPathComponent("library.sqlite")
        self.pdfsURL = self.rootURL.appendingPathComponent("pdfs", isDirectory: true)
        self.contextsURL = self.rootURL.appendingPathComponent("contexts", isDirectory: true)
        self.isoFormatter = ISO8601DateFormatter()
        self.isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let rootExisted = fileManager.fileExists(atPath: self.rootURL.path)
        if rootExisted {
            let rootValues = try self.rootURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard rootValues.isSymbolicLink != true else { throw PaperDeskError.invalid("资料库路径不能是符号链接") }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: self.rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw PaperDeskError.invalid("资料库路径必须是专用目录")
            }
            let entries = try fileManager.contentsOfDirectory(atPath: self.rootURL.path)
            let containsDatabase = fileManager.fileExists(atPath: self.databaseURL.path)
            guard entries.isEmpty || containsDatabase else {
                throw PaperDeskError.invalid("资料库目录必须为空，或已经是 PaperDesk 资料库；请新建一个专用文件夹")
            }
        }
        try fileManager.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
        try setPrivateDirectory(self.rootURL)
        try fileManager.createDirectory(at: self.pdfsURL, withIntermediateDirectories: true)
        try setPrivateDirectory(self.pdfsURL)
        try fileManager.createDirectory(at: self.contextsURL, withIntermediateDirectories: true)
        try setPrivateDirectory(self.contextsURL)

        var handle: OpaquePointer?
        let result = sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "无法打开资料库"
            if let handle { sqlite3_close(handle) }
            throw PaperDeskError.invalid("无法打开资料库：\(message)")
        }
        self.database = handle
        do {
            try setPrivateFile(databaseURL)
            try execute("PRAGMA foreign_keys = ON")
            try execute("PRAGMA busy_timeout = 5000")
            try checkSchemaVersion()
            try execute("PRAGMA journal_mode = WAL")
            // Check again under the write lock. A failed migration must leave
            // the prior tables, rows and schema version intact.
            try transaction {
                try checkSchemaVersion()
                try migrate()
            }
        } catch {
            sqlite3_close(handle)
            self.database = nil
            throw error
        }
    }

    deinit {
        if let database { sqlite3_close(database) }
    }

    // MARK: - Public paper API

    public func importPDF(from sourceURL: URL, title: String, pageCount: Int) throws -> Paper {
        guard pageCount > 0 else { throw PaperDeskError.invalid("PDF 页数必须大于零") }
        guard fileManager.fileExists(atPath: sourceURL.path) else { throw PaperDeskError.missing("找不到 PDF 文件") }
        guard fileManager.isReadableFile(atPath: sourceURL.path) else { throw PaperDeskError.invalid("PDF 文件不可读") }
        guard try isPDF(sourceURL) else { throw PaperDeskError.invalid("文件不是有效的 PDF") }

        let hash = try sha256(sourceURL)
        if let existing = try paper(withFileHash: hash) {
            guard fileManager.fileExists(atPath: pdfURL(for: existing).path) else {
                throw PaperDeskError.invalid("资料库中的 PDF 文件已丢失：\(existing.fileName)")
            }
            return existing
        }

        let originalTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = originalTitle.isEmpty ? sourceURL.deletingPathExtension().lastPathComponent : originalTitle
        let paper = Paper(title: displayTitle,
                          fileName: sourceURL.lastPathComponent,
                          fileHash: hash,
                          pageCount: pageCount,
                          projectName: displayTitle)
        let managedURL = pdfURL(for: paper)
        try fileManager.copyItem(at: sourceURL, to: managedURL)
        try setPrivateFile(managedURL)
        do {
            try transaction {
                let projectNumber = try allocateProjectNumber()
                let sql = """
                INSERT INTO papers (id,title,file_name,file_hash,page_count,last_page_index,tags_json,reading_state,bibtex,added_at,updated_at,project_name,project_number)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
                """
                try withStatement(sql) { statement in
                    bindText(statement, 1, paper.id)
                    bindText(statement, 2, paper.title)
                    bindText(statement, 3, paper.fileName)
                    bindText(statement, 4, paper.fileHash)
                    bindInt(statement, 5, paper.pageCount)
                    bindInt(statement, 6, paper.lastPageIndex)
                    bindText(statement, 7, try encodeTags(paper.tags))
                    bindText(statement, 8, paper.readingState)
                    bindText(statement, 9, paper.bibtex)
                    bindDate(statement, 10, paper.addedAt)
                    bindDate(statement, 11, paper.updatedAt)
                    bindText(statement, 12, paper.projectName ?? "")
                    bindInt64(statement, 13, projectNumber)
                    try stepDone(statement)
                }
            }
        } catch {
            try? fileManager.removeItem(at: managedURL)
            if let existing = try? self.paper(withFileHash: hash) { return existing }
            throw error
        }
        // Read the committed row back so dates and any SQLite-normalized values
        // have exactly the same representation as a later reopen/dedup lookup.
        guard let persisted = try self.paper(withID: paper.id) else { throw PaperDeskError.invalid("导入后的文献不存在") }
        return persisted
    }

    public func papers() throws -> [Paper] {
        try withStatement("SELECT id,title,file_name,file_hash,page_count,last_page_index,tags_json,reading_state,bibtex,added_at,updated_at,project_name,project_number FROM papers ORDER BY updated_at DESC, title COLLATE NOCASE ASC") { statement in
            var result: [Paper] = []
            while sqlite3_step(statement) == SQLITE_ROW { result.append(try makePaper(statement)) }
            try checkLastStep(statement)
            return result
        }
    }

    public func paper(id: String) throws -> Paper {
        guard !id.isEmpty else { throw PaperDeskError.invalid("文献 ID 不能为空") }
        guard let paper = try paper(withID: id) else { throw PaperDeskError.missing("找不到文献") }
        return paper
    }

    public func pdfURL(for paper: Paper) -> URL {
        pdfsURL.appendingPathComponent(secureFileName(paper.id) + ".pdf")
    }

    public func annotatedPDFURL(for paper: Paper) -> URL {
        pdfsURL.appendingPathComponent(secureFileName(paper.id) + "-annotated.pdf")
    }

    public func readingPDFURL(for paper: Paper) -> URL {
        let annotated = annotatedPDFURL(for: paper)
        return FileManager.default.fileExists(atPath: annotated.path) ? annotated : pdfURL(for: paper)
    }

    /// The last successful request made by the Codex project bound to this
    /// paper and PDF version. This is kept in the library so the reader can
    /// show a real connection history after it is reopened.
    public func projectContact(paperID: String) throws -> Date? {
        let paper = try paper(id: paperID)
        return try withStatement("SELECT last_contact FROM paper_project_contacts WHERE paper_id = ? AND document_hash = ?") { statement in
            bindText(statement, 1, paperID)
            bindText(statement, 2, paper.fileHash)
            guard sqlite3_step(statement) == SQLITE_ROW else {
                try checkLastStep(statement)
                return nil
            }
            return Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
        }
    }

    /// Records a verified bound-project request. The hash check prevents a
    /// stale Codex project from appearing connected to a newly imported PDF.
    public func recordProjectContact(paperID: String, documentHash: String, at date: Date = Date()) throws {
        let paper = try paper(id: paperID)
        guard paper.fileHash == documentHash else {
            throw PaperDeskError.conflict("Codex 项目绑定的 PDF 版本已经变化")
        }
        try withStatement("""
        INSERT INTO paper_project_contacts (paper_id, document_hash, last_contact)
        VALUES (?, ?, ?)
        ON CONFLICT(paper_id) DO UPDATE SET document_hash = excluded.document_hash,
                                            last_contact = excluded.last_contact
        """) { statement in
            bindText(statement, 1, paperID)
            bindText(statement, 2, documentHash)
            bindDate(statement, 3, date)
            try stepDone(statement)
        }
    }

    public func updateReadingPosition(paperID: String, pageIndex: Int) throws {
        let current = try paper(id: paperID)
        guard pageIndex >= 0, pageIndex < current.pageCount else { throw PaperDeskError.invalid("页码超出文献范围") }
        try transaction {
            try withStatement("UPDATE papers SET last_page_index = ?, updated_at = ? WHERE id = ?") { statement in
                bindInt(statement, 1, pageIndex); bindDate(statement, 2, Date()); bindText(statement, 3, paperID); try stepDone(statement)
            }
        }
    }

    public func setTags(paperID: String, tags: [String]) throws {
        _ = try paper(id: paperID)
        var seen = Set<String>()
        let normalized = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.filter { seen.insert($0).inserted }
        try transaction {
            try withStatement("UPDATE papers SET tags_json = ?, updated_at = ? WHERE id = ?") { statement in
                bindText(statement, 1, try encodeTags(normalized)); bindDate(statement, 2, Date()); bindText(statement, 3, paperID); try stepDone(statement)
            }
        }
    }

    public func setBibliography(paperID: String, bibtex: String) throws {
        _ = try paper(id: paperID)
        try transaction {
            try withStatement("UPDATE papers SET bibtex = ?, updated_at = ? WHERE id = ?") { statement in
                bindText(statement, 1, bibtex); bindDate(statement, 2, Date()); bindText(statement, 3, paperID); try stepDone(statement)
            }
        }
    }

    // MARK: - Paper references

    public func referenceIndex(paperID: String) throws -> PaperReferenceIndex? {
        try withStatement("SELECT state, parser_version, heading_page_index, entry_count, indexed_at, error FROM paper_reference_index WHERE paper_id = ?") { statement in
            bindText(statement, 1, paperID)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            let state = PaperReferenceIndex.State(rawValue: try requiredText(statement, 0)) ?? .failed
            return PaperReferenceIndex(
                paperID: paperID,
                state: state,
                parserVersion: Int(sqlite3_column_int(statement, 1)),
                headingPageIndex: sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 2)),
                entryCount: Int(sqlite3_column_int(statement, 3)),
                indexedAt: sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : date(sqlite3_column_double(statement, 4)),
                error: optionalText(statement, 5)
            )
        }
    }

    public func references(paperID: String) throws -> [PaperReference] {
        try withStatement("SELECT \(referenceColumns) FROM paper_references WHERE paper_id = ? ORDER BY entry_index ASC, label COLLATE NOCASE ASC") { statement in
            bindText(statement, 1, paperID)
            var result: [PaperReference] = []
            while sqlite3_step(statement) == SQLITE_ROW { result.append(try makeReference(statement)) }
            try checkLastStep(statement)
            return result
        }
    }

    public func reference(id: String) throws -> PaperReference? {
        try withStatement("SELECT \(referenceColumns) FROM paper_references WHERE id = ?") { statement in
            bindText(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return try makeReference(statement)
        }
    }

    public func markReferenceIndex(paperID: String, state: PaperReferenceIndex.State,
                                   parserVersion: Int, headingPageIndex: Int? = nil,
                                   entryCount: Int = 0, error: String? = nil) throws {
        _ = try paper(id: paperID)
        let indexedAt = state == .ready ? Date() : nil
        try transaction {
            try withStatement("""
                INSERT INTO paper_reference_index (paper_id,state,parser_version,heading_page_index,entry_count,indexed_at,error)
                VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(paper_id) DO UPDATE SET state=excluded.state,
                    parser_version=excluded.parser_version,
                    heading_page_index=excluded.heading_page_index,
                    entry_count=excluded.entry_count,
                    indexed_at=excluded.indexed_at,
                    error=excluded.error
                """) { statement in
                bindText(statement, 1, paperID)
                bindText(statement, 2, state.rawValue)
                bindInt(statement, 3, parserVersion)
                if let headingPageIndex { bindInt(statement, 4, headingPageIndex) } else { sqlite3_bind_null(statement, 4) }
                bindInt(statement, 5, entryCount)
                if let indexedAt { bindDate(statement, 6, indexedAt) } else { sqlite3_bind_null(statement, 6) }
                if let error { bindText(statement, 7, error) } else { sqlite3_bind_null(statement, 7) }
                try stepDone(statement)
            }
        }
    }

    /// Replaces the locally extracted bibliography. Every unverified row is
    /// rebuilt from the new parse; AI-verified rows survive by fingerprint,
    /// label, or title+year and keep their confirmed fields.
    public func replacePDFBibliography(paperID: String, entries: [PaperReferenceDraft],
                                       headingPageIndex: Int?, parserVersion: Int) throws {
        _ = try paper(id: paperID)
        var seen = Set<String>()
        let drafts = entries.filter { seen.insert($0.fingerprint).inserted }
        let existing = try references(paperID: paperID)
        let verified = existing.filter { $0.source == .pdfBibliography && $0.status == .verified }
        var byFingerprint: [String: PaperReference] = [:]
        var byLabel: [String: PaperReference] = [:]
        var byTitleYear: [String: PaperReference] = [:]
        var titleYearCounts: [String: Int] = [:]
        for reference in verified {
            if let fingerprint = reference.fingerprint, byFingerprint[fingerprint] == nil {
                byFingerprint[fingerprint] = reference
            }
            let label = normalizedReferenceLabel(reference.label)
            if byLabel[label] == nil { byLabel[label] = reference }
            if let key = titleYearKey(label: nil, title: reference.title, year: reference.year) {
                titleYearCounts[key, default: 0] += 1
                byTitleYear[key] = reference
            }
        }
        for (key, count) in titleYearCounts where count > 1 {
            byTitleYear.removeValue(forKey: key)
        }
        let draftLabels = Set(drafts.map { normalizedReferenceLabel($0.label) })
        let now = Date()
        var keptIDs = Set<String>()
        try transaction {
            // Local extraction is disposable. Verified rows are not.
            for reference in existing where reference.source == .pdfBibliography && reference.status == .unverified {
                try withStatement("DELETE FROM paper_references WHERE id = ?") { statement in
                    bindText(statement, 1, reference.id)
                    try stepDone(statement)
                }
            }
            for draft in drafts {
                let label = normalizedReferenceLabel(draft.label)
                let titleYear = titleYearKey(label: nil, title: draft.title, year: draft.year)
                let reference = byFingerprint[draft.fingerprint].flatMap { keptIDs.contains($0.id) ? nil : $0 }
                    ?? byLabel[label].flatMap { keptIDs.contains($0.id) ? nil : $0 }
                    ?? titleYear.flatMap { byTitleYear[$0] }.flatMap { keptIDs.contains($0.id) ? nil : $0 }
                if let reference {
                    keptIDs.insert(reference.id)
                    try withStatement("""
                        UPDATE paper_references SET label=?, entry_index=?, first_author=?, raw_text=?,
                            page_index=?, page_label=?, parser_version=?, updated_at=?
                        WHERE id=?
                        """) { statement in
                        bindText(statement, 1, draft.label)
                        bindInt(statement, 2, draft.entryIndex)
                        bindOptionalText(statement, 3, firstAuthor(from: reference.authors) ?? draft.firstAuthor)
                        bindText(statement, 4, draft.rawText)
                        bindInt(statement, 5, draft.pageIndex)
                        bindText(statement, 6, draft.pageLabel)
                        bindInt(statement, 7, parserVersion)
                        bindDate(statement, 8, now)
                        bindText(statement, 9, reference.id)
                        try stepDone(statement)
                    }
                } else {
                    let reference = PaperReference(
                        paperID: paperID, label: draft.label, entryIndex: draft.entryIndex,
                        authors: draft.authors, firstAuthor: draft.firstAuthor, title: draft.title,
                        year: draft.year, venue: draft.venue, doi: draft.doi, arxivID: draft.arxivID,
                        url: draft.url, rawText: draft.rawText, status: .unverified,
                        source: .pdfBibliography, pageIndex: draft.pageIndex, pageLabel: draft.pageLabel,
                        parserVersion: parserVersion, fingerprint: draft.fingerprint,
                        createdAt: now, updatedAt: now)
                    keptIDs.insert(reference.id)
                    try insertReference(reference)
                }
            }
            // Merge duplicate verified rows that describe the same work as a
            // kept row, or whose label still exists in the new bibliography.
            let kept = verified.filter { keptIDs.contains($0.id) }
            let keptFingerprints = Set(kept.compactMap(\.fingerprint))
            let keptTitleYears = Set(kept.compactMap { titleYearKey(label: nil, title: $0.title, year: $0.year) })
            for reference in verified where !keptIDs.contains(reference.id) {
                let sameWork = reference.fingerprint.map { keptFingerprints.contains($0) } ?? false
                let sameTitleYear = titleYearKey(label: nil, title: reference.title, year: reference.year)
                    .map { keptTitleYears.contains($0) } ?? false
                guard draftLabels.contains(normalizedReferenceLabel(reference.label))
                        || sameWork || sameTitleYear else { continue }
                try withStatement("DELETE FROM paper_references WHERE id = ?") { statement in
                    bindText(statement, 1, reference.id)
                    try stepDone(statement)
                }
            }
            try withStatement("""
                INSERT INTO paper_reference_index (paper_id,state,parser_version,heading_page_index,entry_count,indexed_at,error)
                VALUES (?,?,?,?,?,?,NULL)
                ON CONFLICT(paper_id) DO UPDATE SET state=excluded.state,
                    parser_version=excluded.parser_version,
                    heading_page_index=excluded.heading_page_index,
                    entry_count=excluded.entry_count,
                    indexed_at=excluded.indexed_at,
                    error=NULL
                """) { statement in
                bindText(statement, 1, paperID)
                bindText(statement, 2, PaperReferenceIndex.State.ready.rawValue)
                bindInt(statement, 3, parserVersion)
                if let headingPageIndex { bindInt(statement, 4, headingPageIndex) } else { sqlite3_bind_null(statement, 4) }
                bindInt(statement, 5, drafts.count)
                bindDate(statement, 6, now)
                try stepDone(statement)
            }
        }
    }

    private func normalizedReferenceLabel(_ label: String) -> String {
        label.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    private func titleYearKey(label: String?, title: String?, year: Int?) -> String? {
        guard let year, let title else { return nil }
        let normalized = title.lowercased().filter { $0.isLetter || $0.isNumber }
        guard normalized.count >= 4 else { return nil }
        return normalized + "|" + String(year)
    }

    @discardableResult
    public func verifyReference(id: String, authors: String?, title: String?, year: Int?,
                                venue: String?, doi: String?, arxivID: String?, url: String?,
                                bibtex: String?, verifiedBy: String, evidenceURL: String?) throws -> PaperReference {
        guard let current = try reference(id: id) else { throw PaperDeskError.missing("找不到这条参考文献") }
        let now = Date()
        let nextAuthors = nonEmpty(authors) ?? current.authors
        let nextTitle = nonEmpty(title) ?? current.title
        let nextVenue = nonEmpty(venue) ?? current.venue
        let nextDOI = nonEmpty(doi) ?? current.doi
        let nextArxiv = nonEmpty(arxivID) ?? current.arxivID
        let nextURL = nonEmpty(url) ?? current.url
        let nextBibtex = nonEmpty(bibtex) ?? current.bibtex
        let nextYear = year ?? current.year
        try withStatement("""
            UPDATE paper_references SET authors=?, first_author=?, title=?, year=?, venue=?, doi=?,
                arxiv_id=?, url=?, bibtex=?, status=?, verified_at=?, verified_by=?, evidence_url=?, updated_at=?
            WHERE id=?
            """) { statement in
            bindOptionalText(statement, 1, nextAuthors)
            bindOptionalText(statement, 2, firstAuthor(from: nextAuthors))
            bindOptionalText(statement, 3, nextTitle)
            if let nextYear { bindInt(statement, 4, nextYear) } else { sqlite3_bind_null(statement, 4) }
            bindOptionalText(statement, 5, nextVenue)
            bindOptionalText(statement, 6, nextDOI)
            bindOptionalText(statement, 7, nextArxiv)
            bindOptionalText(statement, 8, nextURL)
            bindOptionalText(statement, 9, nextBibtex)
            bindText(statement, 10, PaperReferenceStatus.verified.rawValue)
            bindDate(statement, 11, now)
            bindText(statement, 12, verifiedBy)
            bindOptionalText(statement, 13, evidenceURL)
            bindDate(statement, 14, now)
            bindText(statement, 15, id)
            try stepDone(statement)
        }
        guard let updated = try reference(id: id) else { throw PaperDeskError.missing("找不到这条参考文献") }
        return updated
    }

    private static let referenceColumns = "id,paper_id,label,entry_index,authors,first_author,title,year,venue,doi,arxiv_id,url,bibtex,raw_text,status,source,page_index,page_label,parser_version,fingerprint,verified_at,verified_by,evidence_url,created_at,updated_at"

    private var referenceColumns: String { Self.referenceColumns }

    private func insertReference(_ reference: PaperReference) throws {
        try withStatement("""
            INSERT INTO paper_references (\(Self.referenceColumns))
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """) { statement in
            bindText(statement, 1, reference.id)
            bindText(statement, 2, reference.paperID)
            bindText(statement, 3, reference.label)
            bindInt(statement, 4, reference.entryIndex)
            bindOptionalText(statement, 5, reference.authors)
            bindOptionalText(statement, 6, reference.firstAuthor)
            bindOptionalText(statement, 7, reference.title)
            if let year = reference.year { bindInt(statement, 8, year) } else { sqlite3_bind_null(statement, 8) }
            bindOptionalText(statement, 9, reference.venue)
            bindOptionalText(statement, 10, reference.doi)
            bindOptionalText(statement, 11, reference.arxivID)
            bindOptionalText(statement, 12, reference.url)
            bindOptionalText(statement, 13, reference.bibtex)
            bindText(statement, 14, reference.rawText)
            bindText(statement, 15, reference.status.rawValue)
            bindText(statement, 16, reference.source.rawValue)
            bindInt(statement, 17, reference.pageIndex)
            bindText(statement, 18, reference.pageLabel)
            bindInt(statement, 19, reference.parserVersion)
            bindOptionalText(statement, 20, reference.fingerprint)
            if let verifiedAt = reference.verifiedAt { bindDate(statement, 21, verifiedAt) } else { sqlite3_bind_null(statement, 21) }
            bindOptionalText(statement, 22, reference.verifiedBy)
            bindOptionalText(statement, 23, reference.evidenceURL)
            bindDate(statement, 24, reference.createdAt)
            bindDate(statement, 25, reference.updatedAt)
            try stepDone(statement)
        }
    }

    private func makeReference(_ statement: OpaquePointer) throws -> PaperReference {
        let year = sqlite3_column_type(statement, 7) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 7))
        return PaperReference(
            id: try requiredText(statement, 0),
            paperID: try requiredText(statement, 1),
            label: try requiredText(statement, 2),
            entryIndex: Int(sqlite3_column_int(statement, 3)),
            authors: optionalText(statement, 4),
            firstAuthor: optionalText(statement, 5),
            title: optionalText(statement, 6),
            year: year,
            venue: optionalText(statement, 8),
            doi: optionalText(statement, 9),
            arxivID: optionalText(statement, 10),
            url: optionalText(statement, 11),
            bibtex: optionalText(statement, 12),
            rawText: try requiredText(statement, 13),
            status: PaperReferenceStatus(rawValue: try requiredText(statement, 14)) ?? .unverified,
            source: PaperReferenceSource(rawValue: try requiredText(statement, 15)) ?? .pdfBibliography,
            pageIndex: Int(sqlite3_column_int(statement, 16)),
            pageLabel: try requiredText(statement, 17),
            parserVersion: Int(sqlite3_column_int(statement, 18)),
            fingerprint: optionalText(statement, 19),
            verifiedAt: sqlite3_column_type(statement, 20) == SQLITE_NULL ? nil : date(sqlite3_column_double(statement, 20)),
            verifiedBy: optionalText(statement, 21),
            evidenceURL: optionalText(statement, 22),
            createdAt: date(sqlite3_column_double(statement, 23)),
            updatedAt: date(sqlite3_column_double(statement, 24))
        )
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func firstAuthor(from authors: String?) -> String? {
        guard let authors = nonEmpty(authors) else { return nil }
        var cleaned = authors.replacingOccurrences(of: "et al.", with: "")
            .replacingOccurrences(of: "et al", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let separator = cleaned.range(of: #"\s+(?:and|&)\s+"#, options: .regularExpression) {
            cleaned = String(cleaned[..<separator.lowerBound])
        }
        let segment: String
        if let comma = cleaned.firstIndex(of: ",") {
            segment = String(cleaned[..<comma])
        } else {
            segment = cleaned
        }
        let words = segment.split(whereSeparator: { !$0.isLetter && $0 != "-" && $0 != "’" && $0 != "'" })
        let candidate = words.count > 1 ? String(words[words.count - 1]) : segment
        let normalized = candidate.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ".,;:()[]")))
        return normalized.count >= 2 ? normalized : nil
    }

    public func setProjectName(paperID: String, name: String) throws {
        _ = try paper(id: paperID)
        try transaction {
            try withStatement("UPDATE papers SET project_name = ? WHERE id = ?") { statement in
                bindText(statement, 1, name.trimmingCharacters(in: .whitespacesAndNewlines)); bindText(statement, 2, paperID); try stepDone(statement)
            }
        }
    }

    public func setReadingState(paperID: String, state: String) throws {
        _ = try paper(id: paperID)
        let normalized = state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["unread", "reading", "read"].contains(normalized) else { throw PaperDeskError.invalid("阅读状态只能是 unread、reading 或 read") }
        try transaction {
            try withStatement("UPDATE papers SET reading_state = ?, updated_at = ? WHERE id = ?") { statement in
                bindText(statement, 1, normalized); bindDate(statement, 2, Date()); bindText(statement, 3, paperID); try stepDone(statement)
            }
        }
    }

    // MARK: - Contexts and notes

    public func saveContext(_ context: ContextSnapshot, imageData: Data? = nil) throws -> ContextSnapshot {
        let paper = try paper(id: context.paperID)
        guard context.documentHash == paper.fileHash else { throw PaperDeskError.conflict("选区对应的 PDF 版本不是当前文献版本") }
        guard context.pageIndex >= 0, context.pageIndex < paper.pageCount else { throw PaperDeskError.invalid("选区页码超出文献范围") }
        guard context.imageRelativePath == nil else { throw PaperDeskError.invalid("不能从调用方接受选区图片路径") }
        for region in context.regions {
            guard region.pageIndex >= 0, region.pageIndex < paper.pageCount,
                  region.x.isFinite, region.y.isFinite, region.width.isFinite, region.height.isFinite,
                  abs(region.x) <= 1_000_000, abs(region.y) <= 1_000_000,
                  region.width > 0, region.height > 0,
                  region.width <= 1_000_000, region.height <= 1_000_000 else {
                throw PaperDeskError.invalid("选区坐标无效")
            }
        }
        if let imageData {
            guard !imageData.isEmpty, imageData.count <= maxContextImageBytes else { throw PaperDeskError.invalid("选区图片大小无效") }
        }
        if let existing = try self.context(id: context.id) {
            let expected = ContextSnapshot(id: existing.id, paperID: context.paperID, documentHash: context.documentHash, pageIndex: context.pageIndex, pageLabel: context.pageLabel, text: context.text, regions: context.regions, imageRelativePath: existing.imageRelativePath, createdAt: existing.createdAt)
            if existing == expected { return existing }
            throw PaperDeskError.conflict("选区快照已经存在且不可修改")
        }

        var stored = context
        if let imageData {
            let relative = "contexts/\(secureFileName(context.id))\(ContextSnapshot.cropImageSuffix)"
            let destination = try safeRelativeURL(relative)
            citationWriteImages?.append(destination)
            try writeAtomically(imageData, to: destination)
            stored.imageRelativePath = relative
        }
        do {
            try transaction {
                try withStatement("INSERT INTO contexts (id,paper_id,document_hash,page_index,page_label,text,regions_json,image_relative_path,created_at) VALUES (?,?,?,?,?,?,?,?,?)") { statement in
                    bindText(statement, 1, stored.id); bindText(statement, 2, stored.paperID); bindText(statement, 3, stored.documentHash)
                    bindInt(statement, 4, stored.pageIndex); bindText(statement, 5, stored.pageLabel); bindText(statement, 6, stored.text)
                    bindText(statement, 7, try encodeRegions(stored.regions)); bindOptionalText(statement, 8, stored.imageRelativePath); bindDate(statement, 9, stored.createdAt)
                    try stepDone(statement)
                }
            }
        } catch {
            if let relative = stored.imageRelativePath, let imageURL = try? safeRelativeURL(relative) { try? fileManager.removeItem(at: imageURL) }
            throw error
        }
        guard let persisted = try self.context(id: stored.id) else { throw PaperDeskError.invalid("保存后的选区不存在") }
        return persisted
    }

    public func context(id: String) throws -> ContextSnapshot? {
        try withStatement("SELECT id,paper_id,document_hash,page_index,page_label,text,regions_json,image_relative_path,created_at FROM contexts WHERE id = ?") { statement in
            bindText(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return try makeContext(statement)
        }
    }

    // MARK: - Reading state and anchored discussion

    /// Keep citation contexts, their images and discussion writes together.
    /// A nested operation can fail independently during optional citation backfill.
    public func withCitationWrite<T>(_ body: () throws -> T) throws -> T {
        let outermost = citationWriteImages == nil
        if outermost { citationWriteImages = [] }
        let imageCount = citationWriteImages?.count ?? 0
        defer {
            if outermost { citationWriteImages = nil }
        }
        do {
            return try transaction(body)
        } catch {
            for url in citationWriteImages?.dropFirst(imageCount) ?? [] {
                try? fileManager.removeItem(at: url)
            }
            citationWriteImages?.removeSubrange(imageCount...)
            throw error
        }
    }

    /// Numbered citations attached to one frozen question snapshot, in
    /// footnote order.
    public func snapshotCitations(snapshotID: String) throws -> [SnapshotCitation] {
        let rows: [(number: Int, contextID: String)] = try withStatement(
            "SELECT number, context_id FROM snapshot_citations WHERE snapshot_id = ? ORDER BY number ASC"
        ) { statement in
            bindText(statement, 1, snapshotID)
            var values: [(Int, String)] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                values.append((Int(sqlite3_column_int(statement, 0)), try requiredText(statement, 1)))
            }
            return values
        }
        return rows.compactMap { row in
            guard let context = try? context(id: row.contextID) else { return nil }
            return SnapshotCitation(number: row.number, context: context)
        }
    }

    /// Registers a context as a footnote of one answer. The first call for a
    /// snapshot starts at 1; repeating the same context returns its existing
    /// number so a retried `cite_passage` never consumes a new footnote.
    @discardableResult
    public func addSnapshotCitation(snapshotID: String, contextID: String, maximum: Int = 32) throws -> SnapshotCitation {
        guard let snapshot = try readingSnapshot(id: snapshotID) else {
            throw PaperDeskError.missing("找不到这份阅读状态快照")
        }
        guard let context = try context(id: contextID) else {
            throw PaperDeskError.missing("找不到引用所在的固定选区")
        }
        guard context.paperID == snapshot.state.paperID,
              context.documentHash == snapshot.state.documentHash else {
            throw PaperDeskError.conflict("引用不属于这次阅读状态的文献版本")
        }
        return try transaction {
            let existingNumber: Int? = try withStatement(
                "SELECT number FROM snapshot_citations WHERE snapshot_id = ? AND context_id = ?"
            ) { statement in
                bindText(statement, 1, snapshotID)
                bindText(statement, 2, contextID)
                guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                return Int(sqlite3_column_int(statement, 0))
            }
            if let existingNumber {
                return SnapshotCitation(number: existingNumber, context: context)
            }
            let count: Int = try withStatement(
                "SELECT COUNT(*), COALESCE(MAX(number), 0) FROM snapshot_citations WHERE snapshot_id = ?"
            ) { statement in
                bindText(statement, 1, snapshotID)
                guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
                return Int(sqlite3_column_int(statement, 0))
            }
            guard count < maximum else {
                throw PaperDeskError.invalid("每条回答最多引用 \(maximum) 处原文")
            }
            let number: Int = try withStatement(
                "SELECT COALESCE(MAX(number), 0) FROM snapshot_citations WHERE snapshot_id = ?"
            ) { statement in
                bindText(statement, 1, snapshotID)
                guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
                return Int(sqlite3_column_int(statement, 0)) + 1
            }
            try withStatement(
                "INSERT INTO snapshot_citations (snapshot_id, context_id, number, created_at) VALUES (?,?,?,?)"
            ) { statement in
                bindText(statement, 1, snapshotID)
                bindText(statement, 2, contextID)
                bindInt(statement, 3, number)
                sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970)
                try stepDone(statement)
            }
            return SnapshotCitation(number: number, context: context)
        }
    }

    public func readingState(paperID: String) throws -> PaperReadingState {
        let paper = try paper(id: paperID)
        return try withStatement("SELECT document_hash,page_index,visible_regions_json,selections_json,next_label,updated_at,focused_context_id FROM reading_states WHERE paper_id = ?") { statement in
            bindText(statement, 1, paperID)
            guard sqlite3_step(statement) == SQLITE_ROW else {
                return PaperReadingState(paperID: paper.id, documentHash: paper.fileHash,
                                         pageIndex: paper.lastPageIndex, updatedAt: paper.updatedAt)
            }
            let hash = try requiredText(statement, 0)
            guard hash == paper.fileHash else {
                throw PaperDeskError.conflict("阅读状态对应的 PDF 版本已经变化")
            }
            return PaperReadingState(
                paperID: paperID,
                documentHash: hash,
                pageIndex: Int(sqlite3_column_int(statement, 1)),
                visibleRegions: try decodeRegions(requiredText(statement, 2)),
                selections: try JSONDecoder().decode([ReadingSelection].self, from: Data(requiredText(statement, 3).utf8)),
                nextLabel: Int(sqlite3_column_int(statement, 4)),
                updatedAt: date(sqlite3_column_double(statement, 5)),
                focusedContextID: optionalText(statement, 6)
            )
        }
    }

    public func saveReadingState(_ state: PaperReadingState) throws {
        let paper = try paper(id: state.paperID)
        try validateReadingState(state, paper: paper)
        let regions = try encodeRegions(state.visibleRegions)
        let selections = String(decoding: try JSONEncoder().encode(state.selections), as: UTF8.self)
        try transaction {
            try withStatement("""
            INSERT INTO reading_states (paper_id,document_hash,page_index,visible_regions_json,selections_json,next_label,updated_at,focused_context_id)
            VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(paper_id) DO UPDATE SET document_hash=excluded.document_hash,page_index=excluded.page_index,
              visible_regions_json=excluded.visible_regions_json,selections_json=excluded.selections_json,
              next_label=excluded.next_label,updated_at=excluded.updated_at,focused_context_id=excluded.focused_context_id
            """) { statement in
                bindText(statement, 1, state.paperID); bindText(statement, 2, state.documentHash); bindInt(statement, 3, state.pageIndex)
                bindText(statement, 4, regions); bindText(statement, 5, selections); bindInt(statement, 6, state.nextLabel); bindDate(statement, 7, state.updatedAt)
                bindOptionalText(statement, 8, state.focusedContextID)
                try stepDone(statement)
            }
            try withStatement("UPDATE papers SET last_page_index = ?, updated_at = ? WHERE id = ?") { statement in
                bindInt(statement, 1, state.pageIndex); bindDate(statement, 2, state.updatedAt); bindText(statement, 3, state.paperID); try stepDone(statement)
            }
        }
    }

    public func freezeReadingState(_ snapshot: ReadingQuestionSnapshot) throws {
        let paper = try paper(id: snapshot.state.paperID)
        try validateReadingState(snapshot.state, paper: paper)
        let goal = String(snapshot.readingGoal.trimmingCharacters(in: .whitespacesAndNewlines).prefix(12_000))
        let stateJSON = String(decoding: try JSONEncoder().encode(snapshot.state), as: UTF8.self)
        let linkJSON = try snapshot.goalLink.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let suggestionLinkJSON = try snapshot.suggestionGoalLink.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let externalTurnJSON = try snapshot.externalTurn.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try transaction {
            if let existing = try readingSnapshot(id: snapshot.id) {
                guard existing.state == snapshot.state, existing.readingGoal == goal,
                      existing.goalLink == snapshot.goalLink,
                      existing.suggestionGoalLink == snapshot.suggestionGoalLink,
                      existing.externalTurn == snapshot.externalTurn else {
                    throw PaperDeskError.conflict("阅读问题快照已经存在且不可修改")
                }
                return
            }
            try withStatement("INSERT INTO reading_snapshots (id,paper_id,document_hash,state_json,reading_goal,created_at,goal_link_json,suggestion_goal_link_json,external_turn_json) VALUES (?,?,?,?,?,?,?,?,?)") { statement in
                bindText(statement, 1, snapshot.id); bindText(statement, 2, paper.id); bindText(statement, 3, paper.fileHash)
                bindText(statement, 4, stateJSON); bindText(statement, 5, goal); bindDate(statement, 6, snapshot.createdAt)
                bindOptionalText(statement, 7, linkJSON); bindOptionalText(statement, 8, suggestionLinkJSON)
                bindOptionalText(statement, 9, externalTurnJSON); try stepDone(statement)
            }
        }
    }

    public func readingSnapshot(id: String) throws -> ReadingQuestionSnapshot? {
        try withStatement("SELECT state_json,reading_goal,created_at,goal_link_json,suggestion_goal_link_json,external_turn_json FROM reading_snapshots WHERE id = ?") { statement in
            bindText(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            let state = try JSONDecoder().decode(PaperReadingState.self, from: Data((try requiredText(statement, 0)).utf8))
            let link = try optionalText(statement, 3).map { try JSONDecoder().decode(ReadingGoalLink.self, from: Data($0.utf8)) }
            let suggestionLink = try optionalText(statement, 4).map { try JSONDecoder().decode(ReadingGoalLink.self, from: Data($0.utf8)) }
            let externalTurn = try optionalText(statement, 5).map { try JSONDecoder().decode(ExternalReadingTurn.self, from: Data($0.utf8)) }
            return ReadingQuestionSnapshot(id: id, state: state, readingGoal: try requiredText(statement, 1),
                                           createdAt: date(sqlite3_column_double(statement, 2)), goalLink: link,
                                           suggestionGoalLink: suggestionLink, externalTurn: externalTurn)
        }
    }

    public func externalReadingTurnIsComplete(_ key: String) throws -> Bool {
        try withStatement("SELECT 1 FROM external_reading_turn_completions WHERE turn_id = ?") { statement in
            bindText(statement, 1, key)
            return sqlite3_step(statement) == SQLITE_ROW
        }
    }

    public func completeExternalReadingTurn(_ key: String, paperID: String) throws {
        try withStatement("INSERT OR IGNORE INTO external_reading_turn_completions (turn_id, paper_id) VALUES (?, ?)") { statement in
            bindText(statement, 1, key)
            bindText(statement, 2, paperID)
            try stepDone(statement)
        }
    }

    // MARK: - Goal reading progress

    /// Returns the durable reason the reader recorded before turning a
    /// question into a formal goal. There is at most one value per paper;
    /// `nil` means that no draft motivation is currently saved.
    public func readingGoalMotivation(paperID: String) throws -> String? {
        _ = try paper(id: paperID)
        return try withStatement("SELECT motivation FROM reading_goal_motivations WHERE paper_id = ?") { statement in
            bindText(statement, 1, paperID)
            guard sqlite3_step(statement) == SQLITE_ROW else {
                try checkLastStep(statement)
                return nil
            }
            return optionalText(statement, 0)
        }
    }

    /// Saves one pre-goal motivation for a paper. Passing nil clears the
    /// draft. Non-empty text is kept verbatim (including surrounding spaces
    /// and line breaks), up to the same 2,000-character limit used by the
    /// planner. This is separate from formal goals so an interrupted proposal
    /// flow can resume without losing the user's reason for reading.
    public func saveReadingGoalMotivation(_ motivation: String?, paperID: String) throws {
        _ = try paper(id: paperID)
        let value: String?
        if let motivation {
            guard !motivation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PaperDeskError.invalid("阅读动机不能为空")
            }
            let limited = String(motivation.prefix(2_000))
            guard !limited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PaperDeskError.invalid("阅读动机不能为空")
            }
            value = limited
        } else {
            value = nil
        }
        try transaction {
            guard let value, !value.isEmpty else {
                try withStatement("DELETE FROM reading_goal_motivations WHERE paper_id = ?") { statement in
                    bindText(statement, 1, paperID)
                    try stepDone(statement)
                }
                return
            }
            try withStatement("""
                INSERT INTO reading_goal_motivations (paper_id,motivation,updated_at)
                VALUES (?,?,?)
                ON CONFLICT(paper_id) DO UPDATE SET motivation=excluded.motivation,
                                                    updated_at=excluded.updated_at
                """) { statement in
                bindText(statement, 1, paperID)
                bindText(statement, 2, value)
                bindDate(statement, 3, Date())
                try stepDone(statement)
            }
        }
    }

    /// Alias with a verb that reads naturally at call sites that treat this
    /// as a per-paper setting.
    public func setReadingGoalMotivation(_ motivation: String?, paperID: String) throws {
        try saveReadingGoalMotivation(motivation, paperID: paperID)
    }

    /// Short spelling used by the goal planner. It is an alias rather than a
    /// separate store so both names always read and write the same row.
    public func readingMotivation(paperID: String) throws -> String? {
        try readingGoalMotivation(paperID: paperID)
    }

    /// Short spelling used by the goal planner. Blank text is rejected; use
    /// `clearReadingGoalMotivation` for an explicit clear operation.
    public func setReadingMotivation(_ motivation: String, paperID: String) throws {
        try saveReadingGoalMotivation(motivation, paperID: paperID)
    }

    /// Explicitly clears a saved pre-goal motivation.
    public func clearReadingGoalMotivation(paperID: String) throws {
        try saveReadingGoalMotivation(nil, paperID: paperID)
    }

    /// Returns the durable, bounded set of unread external writes grouped by
    /// paper. There is at most one marker for each paper and write kind, so
    /// repeated answers or goal revisions do not create an unbounded queue.
    public func unreadReaderWrites() throws -> [String: Set<ReaderWriteKind>] {
        try withStatement("SELECT paper_id,kind FROM reader_unread_writes ORDER BY paper_id ASC, kind ASC") { statement in
            var result: [String: Set<ReaderWriteKind>] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                let paperID = try requiredText(statement, 0)
                guard let kind = ReaderWriteKind(rawValue: try requiredText(statement, 1)) else {
                    throw PaperDeskError.invalid("资料库包含未知的阅读写入类型")
                }
                result[paperID, default: []].insert(kind)
            }
            try checkLastStep(statement)
            return result
        }
    }

    /// Clears one unread external-write marker for a paper. The operation is
    /// idempotent, which keeps UI refreshes safe to repeat after a reopen.
    public func markReaderWritesAsRead(_ kind: ReaderWriteKind, paperID: String) throws {
        guard !paperID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PaperDeskError.invalid("文献 ID 不能为空")
        }
        try transaction {
            try withStatement("DELETE FROM reader_unread_writes WHERE paper_id = ? AND kind = ?") { statement in
                bindText(statement, 1, paperID)
                bindText(statement, 2, kind.rawValue)
                try stepDone(statement)
            }
        }
    }

    public func readingFinalTaskDrafts() throws -> [Data] {
        try withStatement("SELECT draft_json FROM reading_final_task_drafts") { statement in
            var drafts: [Data] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                drafts.append(Data((try requiredText(statement, 0)).utf8))
            }
            try checkLastStep(statement)
            return drafts
        }
    }

    public func saveReadingFinalTaskDraft(paperID: String, data: Data,
                                          notifyReader: Bool = false) throws {
        let draftJSON = String(decoding: data, as: UTF8.self)
        try transaction {
            let previousDraft: String? = try withStatement("SELECT draft_json FROM reading_final_task_drafts WHERE paper_id = ?") { statement in
                bindText(statement, 1, paperID)
                guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                return optionalText(statement, 0)
            }
            try withStatement("""
            INSERT INTO reading_final_task_drafts(paper_id,draft_json) VALUES (?,?)
            ON CONFLICT(paper_id) DO UPDATE SET draft_json=excluded.draft_json
            """) { statement in
                bindText(statement, 1, paperID)
                bindText(statement, 2, draftJSON)
                try stepDone(statement)
            }
            if notifyReader, previousDraft != draftJSON {
                try markReaderWriteUnreadInTransaction(.goal, paperID: paperID)
            }
        }
    }

    public func clearReadingFinalTaskDraft(paperID: String) throws {
        try withStatement("DELETE FROM reading_final_task_drafts WHERE paper_id = ?") { statement in
            bindText(statement, 1, paperID)
            try stepDone(statement)
        }
    }

    /// Returns pending child/first-layer goal proposal payloads in their
    /// creation order.  The app owns proposal decoding because the storage
    /// target must not depend on PaperDeskApp's model types.
    public func readingGoalProposalDrafts() throws -> [Data] {
        try withStatement("SELECT draft_json FROM reading_goal_proposals ORDER BY created_at ASC, proposal_id ASC") { statement in
            var drafts: [Data] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                drafts.append(Data((try requiredText(statement, 0)).utf8))
            }
            try checkLastStep(statement)
            return drafts
        }
    }

    /// Saves or revises one pending child/first-layer proposal while keeping
    /// its original creation position stable.
    public func saveReadingGoalProposalDraft(proposalID: String, data: Data,
                                             notifyPaperID: String? = nil) throws {
        guard !proposalID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PaperDeskError.invalid("目标提议编号不能为空")
        }
        if let notifyPaperID,
           notifyPaperID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PaperDeskError.invalid("通知所属的文献 ID 不能为空")
        }
        let draftJSON = String(decoding: data, as: UTF8.self)
        try transaction {
            let previousDraft: String? = try withStatement("SELECT draft_json FROM reading_goal_proposals WHERE proposal_id = ?") { statement in
                bindText(statement, 1, proposalID)
                guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                return optionalText(statement, 0)
            }
            try withStatement("""
            INSERT INTO reading_goal_proposals(proposal_id,draft_json,created_at,updated_at)
            VALUES (?,?,?,?)
            ON CONFLICT(proposal_id) DO UPDATE SET draft_json=excluded.draft_json,
                                                  updated_at=excluded.updated_at
            """) { statement in
                bindText(statement, 1, proposalID)
                bindText(statement, 2, draftJSON)
                let now = Date()
                bindDate(statement, 3, now)
                bindDate(statement, 4, now)
                try stepDone(statement)
            }
            if let notifyPaperID, previousDraft != draftJSON {
                try markReaderWriteUnreadInTransaction(.goal, paperID: notifyPaperID)
            }
        }
    }

    public func clearReadingGoalProposalDraft(proposalID: String) throws {
        try withStatement("DELETE FROM reading_goal_proposals WHERE proposal_id = ?") { statement in
            bindText(statement, 1, proposalID)
            try stepDone(statement)
        }
    }

    /// Returns all reading goals, newest first. Completed goals remain in the
    /// history and are never implicitly reactivated.
    public func readingGoals() throws -> [ReadingGoalSession] {
        try withStatement("SELECT session_json FROM reading_goals ORDER BY created_at DESC, id ASC") { statement in
            var result: [ReadingGoalSession] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                result.append(try JSONDecoder().decode(ReadingGoalSession.self,
                                                        from: Data((try requiredText(statement, 0)).utf8)))
            }
            try checkLastStep(statement)
            return result
        }
    }

    /// Returns the goal currently shown in the reader's focus area.
    ///
    /// The optional paper scope is important now that each document can keep
    /// its own focus. The no-argument form remains for older callers that
    /// only need to inspect whether any focus exists.
    public func activeReadingGoal() throws -> ReadingGoalSession? {
        try activeReadingGoal(paperID: nil)
    }

    public func activeReadingGoal(paperID: String) throws -> ReadingGoalSession? {
        try activeReadingGoal(paperID: Optional(paperID))
    }

    private func activeReadingGoal(paperID: String?) throws -> ReadingGoalSession? {
        let sql: String
        if paperID == nil {
            sql = "SELECT session_json FROM reading_goals WHERE active = 1 ORDER BY created_at DESC, id ASC LIMIT 1"
        } else {
            sql = "SELECT session_json FROM reading_goals WHERE active = 1 AND json_extract(source_json, '$.paperID') = ? ORDER BY created_at DESC, id ASC LIMIT 1"
        }
        return try withStatement(sql) { statement in
            if let paperID { bindText(statement, 1, paperID) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return try JSONDecoder().decode(ReadingGoalSession.self,
                                            from: Data((try requiredText(statement, 0)).utf8))
        }
    }

    /// Saves a goal and, when requested, links the originating archived answer
    /// in the same SQLite transaction. This keeps a newly adopted child task
    /// and its source answer together even if the app is interrupted.
    public func saveReadingGoal(_ goal: ReadingGoalSession, activate: Bool = false,
                                attaching source: ReadingGoalSource? = nil,
                                consumingFinalTaskDraft: Bool = false) throws {
        let attachments = source.map { [ReadingGoalAttachment(source: $0)] } ?? []
        try saveReadingGoal(goal, activate: activate, attachments: attachments,
                            consumingFinalTaskDraft: consumingFinalTaskDraft)
    }

    /// Saves a goal and attaches zero or more archived answers in the same
    /// transaction. This is the bulk form used when a planner creates several
    /// tasks under one frozen parent. An attachment with no task ID points at
    /// the goal's current task for backwards compatibility.
    public func saveReadingGoal(_ goal: ReadingGoalSession, activate: Bool = false,
                                attachments: [ReadingGoalAttachment], consumingFinalTaskDraft: Bool = false,
                                consumingProposalID: String? = nil) throws {
        try transaction {
            // Normalize and validate while the write lock is held. In
            // particular, normalizedGoal reads sibling tasks for the
            // dependency graph; doing this before BEGIN IMMEDIATE would let
            // two connections validate against different graph snapshots and
            // then commit opposite cross-goal edges.
            let normalized = try normalizedGoal(goal)
            if activate, normalized.completedAt != nil {
                throw PaperDeskError.conflict("已完成的阅读目标不能重新设为当前目标")
            }
            for attachment in attachments {
                let source = attachment.source
                guard let messageID = source.messageID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !messageID.isEmpty else {
                    throw PaperDeskError.invalid("关联目标需要一个已归档回答")
                }
                try validateGoalSource(source)
                try validateGoalMessage(source.paperID, messageID: messageID)
            }
            let goalJSON = String(decoding: try JSONEncoder().encode(normalized), as: UTF8.self)
            let existingActive: Bool? = try withStatement("SELECT active,session_json FROM reading_goals WHERE id = ?") { statement in
                bindText(statement, 1, normalized.id)
                guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                let saved = try JSONDecoder().decode(ReadingGoalSession.self,
                    from: Data((try requiredText(statement, 1)).utf8))
                guard saved.title == normalized.title, saved.motivation == normalized.motivation,
                      saved.scopeExplanation == normalized.scopeExplanation, saved.source == normalized.source,
                      saved.documentEvidence == normalized.documentEvidence,
                      saved.completionCriteria == normalized.completionCriteria,
                      saved.evidenceAnchors == normalized.evidenceAnchors,
                      saved.referenceOrigin == normalized.referenceOrigin else {
                    throw PaperDeskError.conflict("已保存的主目标已锁定。可以添加新的主目标。")
                }
                return sqlite3_column_int(statement, 0) != 0
            }
            if consumingFinalTaskDraft,
               try readingGoals().contains(where: {
                   $0.source.paperID == normalized.source.paperID && $0.isDocumentBasedFinalTask
               }) {
                throw PaperDeskError.conflict("这篇论文已经有已保存的主目标。")
            }
            if activate {
                try withStatement("UPDATE reading_goals SET active = 0 WHERE active = 1 AND json_extract(source_json, '$.paperID') = ?") { statement in
                    bindText(statement, 1, normalized.source.paperID)
                    try stepDone(statement)
                }
            }
            let active = normalized.completedAt == nil && (activate || existingActive == true)
            try withStatement("""
                INSERT INTO reading_goals (id,title,source_json,created_at,session_json,active)
                VALUES (?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET title=excluded.title,source_json=excluded.source_json,
                  session_json=excluded.session_json,created_at=reading_goals.created_at,active=excluded.active
                """) { statement in
                bindText(statement, 1, normalized.id)
                bindText(statement, 2, normalized.title)
                bindText(statement, 3, try encodeGoalSource(normalized.source))
                bindDate(statement, 4, normalized.createdAt)
                bindText(statement, 5, goalJSON)
                bindInt(statement, 6, active ? 1 : 0)
                try stepDone(statement)
            }
            for attachment in attachments {
                let source = attachment.source
                guard let messageID = source.messageID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !messageID.isEmpty else { continue }
                let link = ReadingGoalLink(goalID: normalized.id,
                                           taskID: attachment.taskID ?? normalized.currentTaskID)
                try setReadingGoalLinkInTransaction(link, paperID: source.paperID, messageID: messageID)
            }
            if consumingFinalTaskDraft {
                let paperID = normalized.source.paperID
                try clearReadingFinalTaskDraft(paperID: paperID)
                try withStatement("DELETE FROM reading_goal_motivations WHERE paper_id = ?") { statement in
                    bindText(statement, 1, paperID)
                    try stepDone(statement)
                }
            }
            if let consumingProposalID {
                try clearReadingGoalProposalDraft(proposalID: consumingProposalID)
                guard sqlite3_changes(database) == 1 else {
                    throw PaperDeskError.conflict("这条目标草案已处理。")
                }
            }
        }
    }

    /// Label-compatible spelling for callers that naturally describe the
    /// attached archived answers as sources.
    public func saveReadingGoal(_ goal: ReadingGoalSession, activate: Bool = false,
                                attachingSources sources: [ReadingGoalAttachment],
                                consumingProposalID: String? = nil) throws {
        try saveReadingGoal(goal, activate: activate, attachments: sources,
                            consumingProposalID: consumingProposalID)
    }

    /// Clears the current goal without deleting its history.
    public func clearActiveReadingGoal() throws {
        try execute("UPDATE reading_goals SET active = 0 WHERE active = 1")
    }

    /// Clears only the focus belonging to one paper. History and links remain
    /// intact so reopening the paper can still show its completed record.
    public func clearActiveReadingGoal(paperID: String) throws {
        try withStatement("UPDATE reading_goals SET active = 0 WHERE active = 1 AND json_extract(source_json, '$.paperID') = ?") { statement in
            bindText(statement, 1, paperID)
            try stepDone(statement)
        }
    }

    /// Finds the goal/task associated with one archived assistant answer.
    public func readingGoalLink(paperID: String, messageID: String) throws -> ReadingGoalLink? {
        try withStatement("SELECT goal_id,task_id FROM reading_goal_links WHERE paper_id = ? AND message_id = ?") { statement in
            bindText(statement, 1, paperID); bindText(statement, 2, messageID)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return ReadingGoalLink(goalID: try requiredText(statement, 0), taskID: optionalText(statement, 1))
        }
    }

    /// Reads all goal links for one paper in one query. This is used by the
    /// focus panel when it refreshes a long conversation transcript.
    public func readingGoalLinks(paperID: String) throws -> [String: ReadingGoalLink] {
        _ = try paper(id: paperID)
        return try withStatement("SELECT message_id,goal_id,task_id FROM reading_goal_links WHERE paper_id = ?") { statement in
            bindText(statement, 1, paperID)
            var result: [String: ReadingGoalLink] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                let messageID = try requiredText(statement, 0)
                let goalID = try requiredText(statement, 1)
                result[messageID] = ReadingGoalLink(goalID: goalID, taskID: optionalText(statement, 2))
            }
            try checkLastStep(statement)
            return result
        }
    }

    /// Attaches or detaches an archived answer from a goal. The answer may
    /// come from another paper, which is what makes cross-paper study paths
    /// possible.
    public func setReadingGoalLink(_ link: ReadingGoalLink?, paperID: String, messageID: String) throws {
        let normalizedPaperID = paperID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMessageID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPaperID.isEmpty, !normalizedMessageID.isEmpty else {
            throw PaperDeskError.invalid("目标关联缺少文献或回答编号")
        }
        _ = try paper(id: normalizedPaperID)
        try transaction {
            if let link {
                try setReadingGoalLinkInTransaction(link, paperID: normalizedPaperID, messageID: normalizedMessageID)
            } else {
                try withStatement("DELETE FROM reading_goal_links WHERE paper_id = ? AND message_id = ?") { statement in
                    bindText(statement, 1, normalizedPaperID); bindText(statement, 2, normalizedMessageID); try stepDone(statement)
                }
            }
        }
    }

    /// Returns source locations in the order answers were attached to this
    /// goal. Invalid historical links are ignored so a partially imported
    /// transcript cannot make the whole focus view unreadable.
    public func readingGoalSources(goalID: String) throws -> [ReadingGoalSource] {
        let normalizedGoalID = goalID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard try goalExists(normalizedGoalID) else { throw PaperDeskError.missing("找不到阅读目标") }
        let rows: [(paperID: String, messageID: String)] = try withStatement("""
            SELECT paper_id,message_id FROM reading_goal_links WHERE goal_id = ?
            ORDER BY created_at ASC, paper_id ASC, message_id ASC
            """) { statement in
            bindText(statement, 1, normalizedGoalID)
            var values: [(String, String)] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                values.append((try requiredText(statement, 0), try requiredText(statement, 1)))
            }
            try checkLastStep(statement)
            return values
        }
        var papers: [String: Paper] = [:]
        var messagesByPaper: [String: [String: PaperChatMessage]] = [:]
        for paperID in Set(rows.map(\.paperID)) {
            guard let paper = try? paper(id: paperID), let session = try? chatSession(paperID: paperID) else { continue }
            papers[paperID] = paper
            messagesByPaper[paperID] = Dictionary(session.messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        var result: [ReadingGoalSource] = []
        for row in rows {
            guard let paper = papers[row.paperID], let message = messagesByPaper[row.paperID]?[row.messageID] else { continue }
            let snapshot = message.readingSnapshotID.flatMap { try? readingSnapshot(id: $0) }
            let contextID = message.citations?.first?.contextID ?? message.contextID
                ?? message.sourceContextIDs?.first ?? snapshot?.state.focusedSelection?.id
            let anchor = contextID.flatMap { try? context(id: $0) }
            let pageIndex = anchor?.pageIndex ?? message.sourcePageIndex ?? snapshot?.state.pageIndex ?? 0
            let hash = snapshot?.state.documentHash ?? paper.fileHash
            result.append(ReadingGoalSource(paperID: row.paperID, documentHash: hash,
                                            pageIndex: pageIndex, contextID: anchor?.id,
                                            messageID: row.messageID))
        }
        return result
    }

    public func appendDiscussion(paperID: String, snapshotID: String, question: String, answer: String,
                                 sourceContextIDs: [String], idempotencyKey: String,
                                 citations: [MessageCitation] = [],
                                 origin: RecordOrigin? = nil, manuallyRecorded: Bool = false,
                                 sharedWithAI: Bool = false,
                                 conversationID: String? = nil, conversationTitle: String? = nil,
                                 continuingFrom previousDiscussionID: String? = nil,
                                 feedbackKind: ReadingFeedbackKind? = nil,
                                 feedbackEvidence: String? = nil,
                                 referencedWorks: [MessageReference]? = nil,
                                 citationWarnings: [String]? = nil,
                                 answerMode: ReadingAnswerMode? = nil,
                                 goalSuggestion: ReadingGoalSuggestion? = nil,
                                 requestFingerprint: String? = nil,
                                 notifyReader: Bool = false) throws -> PaperChatMessage {
        let paper = try paper(id: paperID)
        let snapshot = try readingSnapshot(id: snapshotID)
        guard let snapshot, snapshot.state.paperID == paperID, snapshot.state.documentHash == paper.fileHash else {
            throw PaperDeskError.conflict("讨论所用的阅读状态不属于当前文献版本")
        }
        let questionKey = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let answerKey = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !questionKey.isEmpty, !answerKey.isEmpty else { throw PaperDeskError.invalid("讨论内容不能为空") }
        let hasFeedbackKind = feedbackKind != nil
        let hasFeedbackEvidence = feedbackEvidence != nil
        guard hasFeedbackKind == hasFeedbackEvidence else {
            throw PaperDeskError.invalid("反馈类型和证据必须同时提供")
        }
        if feedbackKind != nil {
            guard !manuallyRecorded else { throw PaperDeskError.invalid("手动记录不能附加阅读反馈") }
            guard let feedbackEvidence,
                  !feedbackEvidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  feedbackEvidence.count <= 240 else {
                throw PaperDeskError.invalid("反馈证据长度必须为 1 到 240 个字符")
            }
            guard questionKey.contains(feedbackEvidence) else {
                throw PaperDeskError.invalid("反馈证据必须逐字来自当前问题")
            }
        }
        let ids = uniqueStrings(sourceContextIDs)
        let allowed = Set(snapshot.state.selections.map(\.id))
        guard ids.allSatisfy({ allowed.contains($0) }) else { throw PaperDeskError.conflict("讨论引用了本次阅读状态之外的选区") }
        let storedCitations = try snapshotCitations(snapshotID: snapshotID)
        let citationContextIDs = Set(storedCitations.map(\.context.id))
        let normalizedCitations: [MessageCitation] = citations.compactMap { citation in
            let contextID = citation.contextID.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = citation.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !contextID.isEmpty, !label.isEmpty else { return nil }
            return MessageCitation(contextID: contextID, label: label, pageLabel: citation.pageLabel)
        }
        guard normalizedCitations.count == citations.count,
              Set(normalizedCitations.map(\.label)).count == normalizedCitations.count,
              normalizedCitations.allSatisfy({ citationContextIDs.contains($0.contextID) }) else {
            throw PaperDeskError.conflict("讨论引用了不属于这份阅读状态的出处")
        }
        let normalizedReferences = referencedWorks.map { works in
            works.filter { !$0.referenceID.isEmpty && !$0.label.isEmpty }
        }
        guard normalizedReferences?.count == referencedWorks?.count,
              (normalizedReferences?.count ?? 0) <= 500,
              Set(normalizedReferences?.map(\.referenceID) ?? []).count == (normalizedReferences?.count ?? 0) else {
            throw PaperDeskError.invalid("讨论包含重复或无效的参考文献链接")
        }
        if let normalizedReferences {
            let availableReferenceIDs = Set(try references(paperID: paperID).map(\.id))
            guard normalizedReferences.allSatisfy({ availableReferenceIDs.contains($0.referenceID) }) else {
                throw PaperDeskError.conflict("讨论引用了不属于当前文献的参考文献条目")
            }
        }
        let normalizedCitationWarnings = citationWarnings?.map {
            String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        }.filter { !$0.isEmpty }
        guard normalizedCitationWarnings?.count ?? 0 <= 20 else {
            throw PaperDeskError.invalid("引用核对提示不能超过 20 条")
        }
        let key = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= 256 else { throw PaperDeskError.invalid("讨论缺少有效的幂等标识") }
        let effectiveOrigin = normalizedOrigin(origin)
        let normalizedConversationID = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveConversationID = normalizedConversationID?.isEmpty == false ? normalizedConversationID : nil
        let normalizedTitle = conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = normalizedTitle?.isEmpty == false ? normalizedTitle : nil
        // Client provenance belongs to the first successful write. Keep the
        // original retry key shape so upgrades and reconnections can replay it.
        var payloadObject: [String: Any] = [
            "paperID": paperID,
            "snapshotID": snapshotID,
            "question": questionKey,
            "answer": answerKey,
            "sourceContextIDs": ids,
            "citations": normalizedCitations.map { ["contextID": $0.contextID, "label": $0.label] }
        ]
        if manuallyRecorded {
            payloadObject["manuallyRecorded"] = true
            payloadObject["sharedWithAI"] = sharedWithAI
        }
        if let previousDiscussionID { payloadObject["previousDiscussionID"] = previousDiscussionID }
        if let feedbackKind, let feedbackEvidence {
            payloadObject["feedbackKind"] = feedbackKind.rawValue
            payloadObject["feedbackEvidence"] = feedbackEvidence
        }
        if let answerMode { payloadObject["answerMode"] = answerMode.rawValue }
        if let goalSuggestion {
            var suggestion: [String: String] = ["title": goalSuggestion.title, "evidence": goalSuggestion.evidence]
            if let rationale = goalSuggestion.rationale,
               !rationale.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                suggestion["rationale"] = rationale
            }
            payloadObject["goalSuggestion"] = suggestion
        }
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: payloadObject, options: [.sortedKeys]), as: UTF8.self)
        if let requestFingerprint { payloadObject["requestFingerprint"] = requestFingerprint }
        let persistedPayload = if requestFingerprint == nil {
            payload
        } else {
            String(decoding: try JSONSerialization.data(withJSONObject: payloadObject, options: [.sortedKeys]), as: UTF8.self)
        }
        return try transaction {
            var session = try chatSession(paperID: paperID)
            if let existing = try discussionRequest(key: key) {
                guard existing.paperID == paperID, existing.payload == payload || existing.payload == persistedPayload else {
                    throw PaperDeskError.conflict("相同请求标识对应了不同的讨论")
                }
                guard let archived = session.messages.first(where: { $0.id == existing.responseID }) else {
                    throw PaperDeskError.missing("找不到这条已归档的讨论")
                }
                return archived
            }
            var resolvedConversationID = effectiveConversationID
            if let previousDiscussionID {
                guard !manuallyRecorded,
                      let previous = session.messages.first(where: { $0.id == previousDiscussionID }),
                      previous.role == .assistant, previous.manuallyRecorded != true, !previous.isExtractiveSummary,
                      previous.origin?.clientSourceLabel == effectiveOrigin?.clientSourceLabel,
                      let previousConversationID = previous.conversationID, !previousConversationID.isEmpty else {
                    throw PaperDeskError.conflict("无法续接此对话。请使用同一篇文献、同一客户端的已归档回答编号。")
                }
                resolvedConversationID = previousConversationID
            }
            let readingFeedback: ReadingFeedback?
            if let feedbackKind, let feedbackEvidence {
                guard let resolvedConversationID = normalizedConversationIdentifier(resolvedConversationID) else {
                    throw PaperDeskError.conflict("无法为反馈找到所属的外部对话")
                }
                let latestAssistant = session.messages.last { message in
                    message.role == .assistant && !message.isExtractiveSummary
                        && normalizedConversationIdentifier(message.conversationID) == resolvedConversationID
                }
                guard let latestAssistant,
                      latestAssistant.manuallyRecorded != true,
                      latestAssistant.origin?.clientSourceLabel == effectiveOrigin?.clientSourceLabel,
                      latestAssistant.origin != nil, effectiveOrigin != nil else {
                    throw PaperDeskError.conflict("无法为反馈找到同一文献、对话和客户端的上一条回答")
                }
                if let previousDiscussionID {
                    guard previousDiscussionID == latestAssistant.id else {
                        throw PaperDeskError.conflict("反馈只能关联同一对话中最新的上一条回答")
                    }
                }
                readingFeedback = ReadingFeedback(kind: feedbackKind, evidence: feedbackEvidence, answerID: latestAssistant.id)
            } else {
                readingFeedback = nil
            }
            let first = snapshot.state.selections.first(where: { ids.contains($0.id) })
            let user = PaperChatMessage(role: .user, text: question, pageLabel: first?.context.pageLabel, contextID: first?.id,
                                        sourcePageIndex: first?.context.pageIndex, readingSnapshotID: snapshotID, sourceContextIDs: ids,
                                        origin: effectiveOrigin, manuallyRecorded: manuallyRecorded, sharedWithAI: sharedWithAI,
                                        conversationID: resolvedConversationID, conversationTitle: effectiveTitle,
                                        readingFeedback: readingFeedback)
            let assistant = PaperChatMessage(role: .assistant, text: answer, pageLabel: first?.context.pageLabel, contextID: first?.id,
                                             sourcePageIndex: first?.context.pageIndex, readingSnapshotID: snapshotID, sourceContextIDs: ids,
                                             origin: effectiveOrigin, manuallyRecorded: manuallyRecorded, sharedWithAI: sharedWithAI,
                                             conversationID: resolvedConversationID, conversationTitle: effectiveTitle,
                                             citations: normalizedCitations.isEmpty ? nil : normalizedCitations,
                                             referencedWorks: normalizedReferences,
                                             citationWarnings: normalizedCitationWarnings?.isEmpty == false ? normalizedCitationWarnings : nil,
                                             answerMode: answerMode, goalSuggestion: goalSuggestion)
            session.messages.append(contentsOf: [user, assistant])
            try saveChatSession(session, paperID: paperID)
            // A goal link captured with the immutable question snapshot is
            // applied only on the first successful archive. Replays return
            // above through the idempotency record and therefore cannot move
            // an already-linked answer.
            // New automatic links are document-local. Keep the low-level link
            // API permissive so older cross-paper history remains readable,
            // but do not create another cross-paper link while archiving a
            // fresh answer.
            if let goalLink = snapshot.goalLink,
               try goalLinkBelongsToPaper(goalLink, paperID: paperID, documentHash: paper.fileHash) {
                try setReadingGoalLinkInTransaction(goalLink, paperID: paperID, messageID: assistant.id)
            }
            try withStatement("INSERT INTO discussion_requests (idempotency_key,paper_id,payload,response_id) VALUES (?,?,?,?)") { statement in
                bindText(statement, 1, key); bindText(statement, 2, paperID); bindText(statement, 3, persistedPayload); bindText(statement, 4, assistant.id); try stepDone(statement)
            }
            if notifyReader, !manuallyRecorded {
                try markReaderWriteUnreadInTransaction(.discussion, paperID: paperID)
            }
            return assistant
        }
    }

    /// Changes whether a manually recorded discussion may be returned to an
    /// AI client. The identifier is the assistant answer ID returned by
    /// `appendDiscussion`, so callers do not need to rely on message order.
    /// The adjacent user message is updated as part of the same pair so a
    /// later search can return the complete question-and-answer entry.
    public func setManualDiscussionSharing(paperID: String, discussionID: String, shared: Bool) throws {
        _ = try paper(id: paperID)
        guard !discussionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PaperDeskError.invalid("讨论 ID 不能为空")
        }
        try transaction {
            var session = try chatSession(paperID: paperID)
            guard let answerIndex = session.messages.firstIndex(where: { $0.id == discussionID && $0.role == .assistant }) else {
                throw PaperDeskError.missing("找不到这条讨论")
            }
            guard session.messages[answerIndex].manuallyRecorded == true else {
                throw PaperDeskError.invalid("只有手动记录的讨论可以设置共享权限")
            }
            session.messages[answerIndex].sharedWithAI = shared

            // `appendDiscussion` stores the question immediately before its
            // answer. Restrict the pairing to the same snapshot/context so a
            // malformed historical session cannot accidentally modify an
            // unrelated question.
            if answerIndex > 0,
               session.messages[answerIndex - 1].role == .user,
               session.messages[answerIndex - 1].manuallyRecorded == true,
               session.messages[answerIndex - 1].readingSnapshotID == session.messages[answerIndex].readingSnapshotID,
               session.messages[answerIndex - 1].sourceContextIDs == session.messages[answerIndex].sourceContextIDs {
                session.messages[answerIndex - 1].sharedWithAI = shared
            }
            try saveChatSession(session, paperID: paperID)
        }
    }

    public func insertAnchoredNote(_ note: ReadingNote, contextIDs: [String], idempotencyKey: String) throws -> ReadingNote {
        let paper = try paper(id: note.paperID)
        guard note.pageIndex >= 0, note.pageIndex < paper.pageCount, !note.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PaperDeskError.invalid("笔记内容或页码无效") }
        guard ["human", "ai"].contains(note.source), ["draft", "accepted"].contains(note.status), note.revision == 1 else { throw PaperDeskError.invalid("笔记字段无效") }
        var ids = contextIDs
        if ids.isEmpty, let contextID = note.contextID { ids = [contextID] }
        ids = uniqueStrings(ids)
        var contexts: [ContextSnapshot] = []
        for id in ids {
            guard let context = try context(id: id), context.paperID == paper.id, context.documentHash == paper.fileHash else { throw PaperDeskError.conflict("笔记引用了不属于当前文献版本的选区") }
            contexts.append(context)
        }
        if let contextID = note.contextID, !ids.contains(contextID) { throw PaperDeskError.conflict("笔记主来源不在引用列表中") }
        let key = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= 256 else { throw PaperDeskError.invalid("笔记缺少有效的幂等标识") }
        let payload = try notePayload(note) + String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        var stored = note
        stored.origin = normalizedOrigin(note.origin)
        stored.updatedAt = Date()
        return try transaction {
            if let existing = try self.note(idempotencyKey: key) {
                guard existing.requestPayload == payload else { throw PaperDeskError.conflict("相同请求标识对应了不同的笔记") }
                return existing.note
            }
            guard try self.note(id: stored.id) == nil else { throw PaperDeskError.conflict("笔记 ID 已存在") }
            try insertNoteRow(stored, idempotencyKey: key, payload: payload)
            for (index, id) in ids.enumerated() {
                try withStatement("INSERT INTO note_contexts (note_id,context_id,context_index) VALUES (?,?,?)") { statement in
                    bindText(statement, 1, stored.id); bindText(statement, 2, id); bindInt(statement, 3, index); try stepDone(statement)
                }
            }
            return stored
        }
    }

    public func noteContextIDs(noteID: String) throws -> [String] {
        guard let note = try note(id: noteID) else { throw PaperDeskError.missing("找不到笔记") }
        return try withStatement("SELECT context_id FROM note_contexts WHERE note_id = ? ORDER BY context_index ASC") { statement in
            bindText(statement, 1, noteID); var result: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { result.append(try requiredText(statement, 0)) }
            try checkLastStep(statement)
            return result.isEmpty ? (note.contextID.map { [$0] } ?? []) : result
        }
    }

    /// The first successful write freezes a draft's implicit page and sources.
    /// Retrying the same request returns the reader's current copy of that draft.
    public func saveOrReplayExternalNote(tool: String, paperID: String, idempotencyKey: String,
                                         fingerprint: String, create: () throws -> (ReadingNote, String?))
        throws -> (note: ReadingNote, snapshotID: String?) {
        let key = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return try transaction {
            let receipt = try withStatement("""
                SELECT paper_id, fingerprint, note_id, snapshot_id FROM external_note_requests WHERE tool = ? AND request_key = ?
                """) { statement -> (String, String, String, String?)? in
                bindText(statement, 1, tool); bindText(statement, 2, key)
                guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                return (try requiredText(statement, 0), try requiredText(statement, 1),
                        try requiredText(statement, 2), optionalText(statement, 3))
            }
            if let (storedPaper, storedFingerprint, noteID, snapshotID) = receipt {
                guard storedPaper == paperID, storedFingerprint == fingerprint else {
                    throw PaperDeskError.conflict("相同请求标识对应了不同的笔记")
                }
                guard let saved = try note(id: noteID) else { throw PaperDeskError.missing("找不到这条已保存的笔记") }
                return (saved, snapshotID)
            }
            let (saved, snapshotID) = try create()
            try withStatement("""
                INSERT INTO external_note_requests (tool, request_key, paper_id, fingerprint, note_id, snapshot_id)
                VALUES (?, ?, ?, ?, ?, ?)
                """) { statement in
                bindText(statement, 1, tool); bindText(statement, 2, key); bindText(statement, 3, paperID)
                bindText(statement, 4, fingerprint); bindText(statement, 5, saved.id)
                bindOptionalText(statement, 6, snapshotID); try stepDone(statement)
            }
            return (saved, snapshotID)
        }
    }

    private func validateReadingState(_ state: PaperReadingState, paper: Paper) throws {
        guard state.paperID == paper.id, state.documentHash == paper.fileHash else { throw PaperDeskError.conflict("阅读状态与文献版本不匹配") }
        guard state.pageIndex >= 0, state.pageIndex < paper.pageCount else { throw PaperDeskError.invalid("阅读页码超出文献范围") }
        for region in state.visibleRegions {
            guard region.pageIndex >= 0, region.pageIndex < paper.pageCount, region.width > 0, region.height > 0 else { throw PaperDeskError.invalid("阅读区域无效") }
        }
        var ids = Set<String>()
        for selection in state.selections {
            guard ids.insert(selection.id).inserted, !selection.label.isEmpty,
                  let context = try context(id: selection.id), context == selection.context,
                  context.paperID == paper.id, context.documentHash == paper.fileHash else { throw PaperDeskError.conflict("阅读选区已失效") }
        }
        if let focusedContextID = state.focusedContextID, !ids.contains(focusedContextID) {
            throw PaperDeskError.conflict("当前指向的选区已失效")
        }
    }

    private func normalizedGoal(_ goal: ReadingGoalSession) throws -> ReadingGoalSession {
        let id = goal.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = goal.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let motivation = try normalizedGoalMotivation(goal.motivation)
        let scopeExplanation = try normalizedGoalText(goal.scopeExplanation, maximum: 4_000, field: "目标范围说明")
        let documentEvidence = try normalizedGoalText(goal.documentEvidence, maximum: 4_000, field: "文献依据")
        let goalCompletionCriteria = try normalizedGoalText(goal.completionCriteria, maximum: 4_000, field: "目标完成标准")
        guard !id.isEmpty, id.count <= 256 else { throw PaperDeskError.invalid("阅读目标编号无效") }
        guard !title.isEmpty, title.count <= 2_000 else { throw PaperDeskError.invalid("阅读目标标题不能为空且不能超过 2,000 个字符") }
        guard goal.tasks.count <= 500 else { throw PaperDeskError.invalid("一个阅读目标最多包含 500 个任务") }
        let sourcePaper = try paper(id: goal.source.paperID)
        guard goal.source.documentHash == sourcePaper.fileHash,
              goal.source.pageIndex >= 0, goal.source.pageIndex < sourcePaper.pageCount else {
            throw PaperDeskError.conflict("阅读目标来源与文献版本不匹配")
        }
        let evidenceAnchors = try normalizedGoalEvidence(goal.evidenceAnchors, paper: sourcePaper,
                                                         mainSource: goal.source)
        var taskIDs = Set<String>()
        var normalizedTasks: [ReadingGoalTask] = []
        for task in goal.tasks {
            guard !task.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  taskIDs.insert(task.id).inserted,
                  !task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !task.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PaperDeskError.invalid("阅读目标包含无效任务")
            }
            let relationship = try normalizedGoalText(task.relationship, maximum: 1_000, field: "任务关系")
            let prerequisiteIDs = task.prerequisiteTaskIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard prerequisiteIDs.count <= 100,
                  prerequisiteIDs.allSatisfy({ !$0.isEmpty && $0.count <= 256 }),
                  Set(prerequisiteIDs).count == prerequisiteIDs.count,
                  !prerequisiteIDs.contains(task.id) else {
                throw PaperDeskError.invalid("阅读目标的前置目标引用无效")
            }
            let completionCriteria = try normalizedGoalText(task.completionCriteria, maximum: 4_000, field: "任务完成标准")
            let sourceLabel = try normalizedGoalText(task.sourceLabel, maximum: 1_000, field: "任务来源标签")
            if let parent = task.parentTaskID { guard taskIDs.contains(parent) else { throw PaperDeskError.conflict("子任务的父任务不存在") } }
            let taskPaper = try paper(id: task.source.paperID)
            guard task.source.documentHash == taskPaper.fileHash,
                  task.source.pageIndex >= 0, task.source.pageIndex < taskPaper.pageCount else {
                throw PaperDeskError.conflict("任务来源与文献版本不匹配")
            }
            let evidenceAnchors = try normalizedGoalEvidence(task.evidenceAnchors, paper: taskPaper,
                                                             mainSource: task.source)
            if let resolutionSource = task.resolutionSource {
                let resolutionPaper = try paper(id: resolutionSource.paperID)
                guard resolutionSource.documentHash == resolutionPaper.fileHash,
                      resolutionSource.pageIndex >= 0, resolutionSource.pageIndex < resolutionPaper.pageCount else {
                    throw PaperDeskError.conflict("任务结论来源与文献版本不匹配")
                }
            }
            normalizedTasks.append(ReadingGoalTask(
                id: task.id, parentTaskID: task.parentTaskID, title: task.title,
                question: task.question, relationship: relationship,
                prerequisiteTaskIDs: prerequisiteIDs,
                completionCriteria: completionCriteria, sourceLabel: sourceLabel,
                source: task.source, createdAt: task.createdAt,
                resolution: task.resolution, resolvedAt: task.resolvedAt,
                resolutionSource: task.resolutionSource, evidenceAnchors: evidenceAnchors))
        }
        // Prerequisites may point at tasks in other goals of the same paper.
        // Read the siblings so a cross-goal link is validated and included in
        // the cycle check instead of becoming a dangling reference.
        let siblingTasks: [ReadingGoalTask] = try readingGoals()
            .filter { $0.id != goal.id && $0.source.paperID == goal.source.paperID }
            .flatMap(\.tasks)
        let allTasks = normalizedTasks + siblingTasks
        let allTaskIDs = Set(allTasks.map(\.id))
        guard allTaskIDs.count == allTasks.count else {
            throw PaperDeskError.conflict("阅读目标任务编号必须唯一")
        }
        var dependencyGraph: [String: [String]] = [:]
        for task in allTasks {
            guard task.prerequisiteTaskIDs.allSatisfy({ allTaskIDs.contains($0) }) else {
                throw PaperDeskError.conflict("前置目标必须属于同一篇文献中的阅读目标")
            }
            // A task depends on its listed prerequisites. The parent-to-child
            // edge captures the hierarchy when checking that a child cannot
            // depend on an ancestor and create a circular explanation path.
            dependencyGraph[task.id, default: []].append(contentsOf: task.prerequisiteTaskIDs)
            if let parent = task.parentTaskID {
                dependencyGraph[parent, default: []].append(task.id)
            }
        }
        var visiting = Set<String>()
        var visited = Set<String>()
        func hasCycle(_ id: String) -> Bool {
            if visiting.contains(id) { return true }
            if visited.contains(id) { return false }
            visiting.insert(id)
            for next in dependencyGraph[id] ?? [] {
                if hasCycle(next) { return true }
            }
            visiting.remove(id)
            visited.insert(id)
            return false
        }
        guard !allTasks.contains(where: { hasCycle($0.id) }) else {
            throw PaperDeskError.conflict("阅读目标的前置关系形成了循环")
        }
        if let current = goal.currentTaskID, !taskIDs.contains(current) { throw PaperDeskError.conflict("当前任务不存在") }
        if let finalSource = goal.finalSource {
            let finalPaper = try paper(id: finalSource.paperID)
            guard finalSource.documentHash == finalPaper.fileHash,
                  finalSource.pageIndex >= 0, finalSource.pageIndex < finalPaper.pageCount else {
                throw PaperDeskError.conflict("结项来源与文献版本不匹配")
            }
        }
        return ReadingGoalSession(id: id, title: title, source: goal.source, createdAt: goal.createdAt,
                                  motivation: motivation, scopeExplanation: scopeExplanation,
                                  documentEvidence: documentEvidence, completionCriteria: goalCompletionCriteria,
                                  currentTaskID: goal.currentTaskID, tasks: normalizedTasks,
                                  finalRecord: goal.finalRecord, completedAt: goal.completedAt,
                                  finalSource: goal.finalSource, evidenceAnchors: evidenceAnchors,
                                  referenceOrigin: goal.referenceOrigin)
    }

    /// Normalizes the bounded, context-based evidence carried by a goal or
    /// child task. Evidence is intentionally tied to the item's paper and
    /// current PDF version. A message ID is not required because an anchor may
    /// come from a page or selection that has never been archived in a
    /// discussion.
    private func normalizedGoalEvidence(_ evidence: [ReadingGoalEvidence]?,
                                        paper: Paper,
                                        mainSource: ReadingGoalSource) throws -> [ReadingGoalEvidence]? {
        guard let evidence else { return nil }
        guard evidence.count <= 10 else {
            throw PaperDeskError.invalid("一个阅读目标最多包含 10 条文献依据")
        }

        var normalized: [ReadingGoalEvidence] = []
        for item in evidence {
            let summary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty else {
                throw PaperDeskError.invalid("文献依据说明不能为空")
            }
            guard summary.count <= 500 else {
                throw PaperDeskError.invalid("文献依据说明不能超过 500 个字符")
            }

            let source = item.source
            guard source.paperID == mainSource.paperID,
                  source.documentHash == paper.fileHash,
                  source.pageIndex >= 0, source.pageIndex < paper.pageCount else {
                throw PaperDeskError.conflict("文献依据与目标的文献版本或页码不匹配")
            }
            guard let contextID = source.contextID,
                  !contextID.isEmpty,
                  let context = try context(id: contextID),
                  context.paperID == paper.id,
                  context.documentHash == paper.fileHash,
                  context.pageIndex == source.pageIndex,
                  !context.regions.isEmpty else {
                throw PaperDeskError.conflict("文献依据选区与目标的文献版本或页码不匹配")
            }

            let normalizedItem = ReadingGoalEvidence(summary: summary, source: source)
            guard !normalized.contains(normalizedItem) else {
                throw PaperDeskError.invalid("文献依据不能重复")
            }
            normalized.append(normalizedItem)
        }
        return normalized
    }

    private func normalizedGoalText(_ text: String?, maximum: Int, field: String) throws -> String? {
        guard let text else { return nil }
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count <= maximum else {
            throw PaperDeskError.invalid("\(field)不能超过 \(maximum) 个字符")
        }
        return normalized.isEmpty ? nil : normalized
    }

    private func normalizedGoalMotivation(_ motivation: String?) throws -> String? {
        guard let motivation else { return nil }
        guard !motivation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PaperDeskError.invalid("阅读动机不能为空")
        }
        let limited = String(motivation.prefix(2_000))
        guard !limited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PaperDeskError.invalid("阅读动机不能为空")
        }
        return limited
    }

    private func encodeGoalSource(_ source: ReadingGoalSource) throws -> String {
        String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    }

    private func goalExists(_ goalID: String) throws -> Bool {
        try withStatement("SELECT 1 FROM reading_goals WHERE id = ? LIMIT 1") { statement in
            bindText(statement, 1, goalID); return sqlite3_step(statement) == SQLITE_ROW
        }
    }

    private func validateGoalMessage(_ paperID: String, messageID: String) throws {
        _ = try paper(id: paperID)
        let session = try chatSession(paperID: paperID)
        guard let message = session.messages.first(where: { $0.id == messageID }),
              message.role == .assistant, !message.isExtractiveSummary else {
            throw PaperDeskError.conflict("目标只能关联已归档的回答")
        }
    }

    private func validateGoalSource(_ source: ReadingGoalSource) throws {
        let paper = try paper(id: source.paperID)
        guard source.documentHash == paper.fileHash,
              source.pageIndex >= 0, source.pageIndex < paper.pageCount else {
            throw PaperDeskError.conflict("目标来源与文献版本不匹配")
        }
        if let contextID = source.contextID {
            guard let context = try context(id: contextID), context.paperID == paper.id,
                  context.documentHash == paper.fileHash else {
                throw PaperDeskError.conflict("目标来源选区与文献版本不匹配")
            }
        }
    }

    private func setReadingGoalLinkInTransaction(_ link: ReadingGoalLink,
                                                  paperID: String,
                                                  messageID: String) throws {
        let goalID = link.goalID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goalID.isEmpty, try goalExists(goalID) else { throw PaperDeskError.missing("找不到阅读目标") }
        if let taskID = link.taskID {
            let taskKey = taskID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !taskKey.isEmpty else { throw PaperDeskError.invalid("目标任务编号无效") }
            let goalJSON = try withStatement("SELECT session_json FROM reading_goals WHERE id = ?") { statement -> String? in
                bindText(statement, 1, goalID); guard sqlite3_step(statement) == SQLITE_ROW else { return nil }; return try requiredText(statement, 0)
            }
            guard let goalJSON,
                  try JSONDecoder().decode(ReadingGoalSession.self, from: Data(goalJSON.utf8)).tasks.contains(where: { $0.id == taskKey }) else {
                throw PaperDeskError.missing("找不到阅读目标任务")
            }
        }
        try validateGoalMessage(paperID, messageID: messageID)
        try withStatement("""
            INSERT INTO reading_goal_links (goal_id,task_id,paper_id,message_id,created_at)
            VALUES (?,?,?,?,?)
            ON CONFLICT(paper_id,message_id) DO UPDATE SET goal_id=excluded.goal_id,
              task_id=excluded.task_id,created_at=excluded.created_at
            """) { statement in
            bindText(statement, 1, goalID)
            bindOptionalText(statement, 2, link.taskID?.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(statement, 3, paperID)
            bindText(statement, 4, messageID)
            bindDate(statement, 5, Date())
            try stepDone(statement)
        }
    }

    private func goalLinkBelongsToPaper(_ link: ReadingGoalLink,
                                        paperID: String,
                                        documentHash: String) throws -> Bool {
        let goalJSON: String? = try withStatement(
            "SELECT session_json FROM reading_goals WHERE id = ?"
        ) { statement in
            bindText(statement, 1, link.goalID)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return try requiredText(statement, 0)
        }
        guard let goalJSON else { return false }
        let goal = try JSONDecoder().decode(ReadingGoalSession.self, from: Data(goalJSON.utf8))
        guard goal.source.paperID == paperID, goal.source.documentHash == documentHash else { return false }
        guard let taskID = link.taskID else { return true }
        guard let task = goal.tasks.first(where: { $0.id == taskID }) else { return false }
        return task.source.paperID == paperID && task.source.documentHash == documentHash
    }

    private struct DiscussionRequest { let paperID: String; let payload: String; let responseID: String }

    public func archivedDiscussion(paperID: String, idempotencyKey: String) throws -> PaperChatMessage? {
        guard let request = try discussionRequest(key: idempotencyKey), request.paperID == paperID else { return nil }
        return try chatSession(paperID: paperID).messages.first { $0.id == request.responseID }
    }

    public func replayArchivedDiscussion(paperID: String, idempotencyKey: String,
                                         requestFingerprint: String) throws -> PaperChatMessage? {
        let key = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let request = try discussionRequest(key: key) else { return nil }
        guard request.paperID == paperID else { throw PaperDeskError.conflict("相同请求标识对应了不同的讨论") }
        let payload = try JSONSerialization.jsonObject(with: Data(request.payload.utf8)) as? [String: Any]
        guard let storedFingerprint = payload?["requestFingerprint"] as? String else { return nil }
        guard storedFingerprint == requestFingerprint else {
            throw PaperDeskError.conflict("相同请求标识对应了不同的讨论")
        }
        guard let archived = try archivedDiscussion(paperID: paperID, idempotencyKey: key) else {
            throw PaperDeskError.missing("找不到这条已归档的讨论")
        }
        return archived
    }

    private func discussionRequest(key: String) throws -> DiscussionRequest? {
        try withStatement("SELECT paper_id,payload,response_id FROM discussion_requests WHERE idempotency_key = ?") { statement in
            bindText(statement, 1, key); guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return DiscussionRequest(paperID: try requiredText(statement, 0), payload: try requiredText(statement, 1), responseID: try requiredText(statement, 2))
        }
    }

    public func insertNote(_ note: ReadingNote, idempotencyKey: String? = nil) throws -> ReadingNote {
        let paper = try paper(id: note.paperID)
        guard note.pageIndex >= 0, note.pageIndex < paper.pageCount else { throw PaperDeskError.invalid("笔记页码超出文献范围") }
        guard !note.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PaperDeskError.invalid("笔记内容不能为空") }
        guard ["human", "ai"].contains(note.source) else { throw PaperDeskError.invalid("笔记来源只能是 human 或 ai") }
        guard ["draft", "accepted"].contains(note.status) else { throw PaperDeskError.invalid("笔记状态只能是 draft 或 accepted") }
        guard note.revision == 1 else { throw PaperDeskError.invalid("新笔记的版本必须为 1") }
        if let contextID = note.contextID {
            guard let context = try context(id: contextID) else { throw PaperDeskError.missing("找不到笔记来源选区") }
            guard context.paperID == note.paperID, context.pageIndex == note.pageIndex, context.documentHash == paper.fileHash else { throw PaperDeskError.conflict("笔记来源与文献版本不匹配") }
        }
        let payload = try notePayload(note)
        if let key = normalizedKey(idempotencyKey), let existing = try self.note(idempotencyKey: key) {
            guard existing.requestPayload == payload else { throw PaperDeskError.conflict("相同请求标识对应了不同的笔记内容") }
            return existing.note
        }
        if try self.note(id: note.id) != nil { throw PaperDeskError.conflict("笔记 ID 已存在") }

        var stored = note
        stored.origin = normalizedOrigin(note.origin)
        stored.updatedAt = Date()
        try transaction {
            try insertNoteRow(stored, idempotencyKey: normalizedKey(idempotencyKey), payload: payload)
        }
        guard let persisted = try self.note(id: stored.id) else { throw PaperDeskError.invalid("保存后的笔记不存在") }
        return persisted
    }

    private func insertNoteRow(_ note: ReadingNote, idempotencyKey: String?, payload: String) throws {
        try withStatement("""
        INSERT INTO notes (id,paper_id,context_id,page_index,page_label,quote,content,source,status,revision,created_at,updated_at,idempotency_key,request_payload,origin_json,kind,discussion_id)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """) { statement in
            bindText(statement, 1, note.id); bindText(statement, 2, note.paperID); bindOptionalText(statement, 3, note.contextID)
            bindInt(statement, 4, note.pageIndex); bindText(statement, 5, note.pageLabel); bindText(statement, 6, note.quote); bindText(statement, 7, note.content)
            bindText(statement, 8, note.source); bindText(statement, 9, note.status); bindInt(statement, 10, note.revision); bindDate(statement, 11, note.createdAt)
            bindDate(statement, 12, note.updatedAt); bindOptionalText(statement, 13, idempotencyKey); bindText(statement, 14, payload)
            bindOptionalText(statement, 15, try encodeOrigin(note.origin)); bindOptionalText(statement, 16, note.kind); bindOptionalText(statement, 17, note.discussionID)
            try stepDone(statement)
        }
    }

    /// Persists a model-selected extractive summary as source-only material.
    ///
    /// The note body is assembled here from the already verified PDF strings.
    /// The model never supplies prose to this method. The source rows are kept
    /// separately so the reader can show and navigate to every cited passage.
    public func recordExtractiveSummary(paperID: String, documentHash: String, sources: [ExtractiveSource],
                                        coverage: ExtractiveCoverage? = nil,
                                        origin: RecordOrigin? = nil,
                                        status: String = "accepted") throws -> ReadingNote {
        let paper = try paper(id: paperID)
        guard paper.fileHash == documentHash else { throw PaperDeskError.conflict("摘录对应的 PDF 版本不是当前文献版本") }
        guard !sources.isEmpty else { throw PaperDeskError.invalid("没有可保存的原文摘录") }
        guard status == "draft" || status == "accepted" else {
            throw PaperDeskError.invalid("原文摘录状态无效")
        }

        var seenIDs = Set<String>()
        for source in sources {
            guard !source.id.isEmpty, seenIDs.insert(source.id).inserted else {
                throw PaperDeskError.invalid("原文摘录的来源标识重复或为空")
            }
            guard source.pageIndex >= 0, source.pageIndex < paper.pageCount else {
                throw PaperDeskError.invalid("原文摘录页码超出文献范围")
            }
            guard !source.pageLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PaperDeskError.invalid("原文摘录缺少页码")
            }
            guard !source.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !source.text.contains("\0") else {
                throw PaperDeskError.invalid("原文摘录含有无法完整保存的字符")
            }
        }

        let content = extractiveContent(sources)
        let first = sources[0]
        let note = ReadingNote(
            paperID: paperID,
            pageIndex: first.pageIndex,
            pageLabel: first.pageLabel,
            quote: "",
            content: content,
            source: "ai",
            status: status,
            origin: normalizedOrigin(origin),
            kind: "excerpt"
        )

        // A stable request key makes clicking the action twice idempotent for
        // the same verified source list while allowing a changed list to be
        // recorded as a new reading entry.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let sourcePayload = try encoder.encode(sources)
        let coveragePayload = try coverage.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        let digest = SHA256.hash(data: sourcePayload).map { String(format: "%02x", $0) }.joined()
        let idempotencyKey = "extractive:\(paperID):\(documentHash):\(digest)"
        let payload = try notePayload(note)
        var stored = note
        stored.updatedAt = Date()

        return try transaction {
            if let existing = try self.note(idempotencyKey: idempotencyKey) {
                // The deterministic key is computed from the verified source
                // payload. A later user review may deliberately reorder or
                // remove source rows, so a retry of the original request must
                // return that authoritative edited record rather than treating
                // the review as an idempotency conflict.
                if let coveragePayload { try storeExtractiveCoverage(coveragePayload, noteID: existing.note.id) }
                guard let current = try self.note(id: existing.note.id) else {
                    throw PaperDeskError.missing("原文摘录记录不存在")
                }
                return current
            }
            try insertNoteRow(stored, idempotencyKey: idempotencyKey, payload: payload)
            try withStatement("INSERT INTO extractive_summary_sources (note_id,source_index,source_id,page_index,page_label,text) VALUES (?,?,?,?,?,?)") { statement in
                for (index, source) in sources.enumerated() {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    bindText(statement, 1, stored.id)
                    bindInt(statement, 2, index)
                    bindText(statement, 3, source.id)
                    bindInt(statement, 4, source.pageIndex)
                    bindText(statement, 5, source.pageLabel)
                    bindText(statement, 6, source.text)
                    try stepDone(statement)
                }
            }
            if let coveragePayload { try storeExtractiveCoverage(coveragePayload, noteID: stored.id) }
            return stored
        }
    }

    /// Updates an unapproved extractive summary using only source IDs that are
    /// already attached to that summary. The source rows are rewritten in the
    /// caller's order and the note body is rebuilt from their stored PDF text;
    /// no caller-provided prose can enter an extractive record.
    public func updateExtractiveDraft(noteID: String, orderedSourceIDs: [String], status: String,
                                      expectedRevision: Int) throws -> ReadingNote {
        guard status == "draft" || status == "accepted" else {
            throw PaperDeskError.invalid("原文摘录状态无效")
        }
        guard let current = try note(id: noteID) else { throw PaperDeskError.missing("找不到原文摘录") }
        guard try hasExtractiveSummary(noteID: noteID) else { throw PaperDeskError.invalid("这条笔记不是原文摘录") }
        guard current.status == "draft" else {
            throw PaperDeskError.invalid("已确认的原文摘录不能修改")
        }
        guard current.revision == expectedRevision else { throw PaperDeskError.conflict("原文摘录已被修改，请重新读取后再保存") }

        let originalSources = try extractiveSummary(noteID: noteID)
        guard !orderedSourceIDs.isEmpty else { throw PaperDeskError.invalid("原文摘录至少需要保留一句原文") }
        guard Set(orderedSourceIDs).count == orderedSourceIDs.count else {
            throw PaperDeskError.invalid("原文摘录来源不能重复")
        }
        let byID = Dictionary(uniqueKeysWithValues: originalSources.map { ($0.id, $0) })
        guard orderedSourceIDs.allSatisfy({ byID[$0] != nil }) else {
            throw PaperDeskError.conflict("原文摘录只能使用已核验的来源编号")
        }
        let orderedSources = orderedSourceIDs.compactMap { byID[$0] }
        let content = extractiveContent(orderedSources)
        let firstSource = orderedSources[0]
        let updatedAt = Date()

        try transaction {
            try withStatement("UPDATE notes SET page_index = ?, page_label = ?, content = ?, status = ?, revision = revision + 1, updated_at = ? WHERE id = ? AND revision = ?") { statement in
                bindInt(statement, 1, firstSource.pageIndex)
                bindText(statement, 2, firstSource.pageLabel)
                bindText(statement, 3, content)
                bindText(statement, 4, status)
                bindDate(statement, 5, updatedAt)
                bindText(statement, 6, noteID)
                bindInt(statement, 7, expectedRevision)
                try stepDone(statement)
                guard sqlite3_changes(database) == 1 else {
                    throw PaperDeskError.conflict("原文摘录已被修改，请重新读取后再保存")
                }
            }
            // Rewriting in a delete/insert pair avoids transient UNIQUE
            // conflicts when two existing source rows exchange positions.
            try withStatement("DELETE FROM extractive_summary_sources WHERE note_id = ?") { statement in
                bindText(statement, 1, noteID)
                try stepDone(statement)
            }
            try withStatement("INSERT INTO extractive_summary_sources (note_id,source_index,source_id,page_index,page_label,text) VALUES (?,?,?,?,?,?)") { statement in
                for (index, source) in orderedSources.enumerated() {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    bindText(statement, 1, noteID)
                    bindInt(statement, 2, index)
                    bindText(statement, 3, source.id)
                    bindInt(statement, 4, source.pageIndex)
                    bindText(statement, 5, source.pageLabel)
                    bindText(statement, 6, source.text)
                    try stepDone(statement)
                }
            }
        }
        guard let updated = try note(id: noteID) else { throw PaperDeskError.missing("保存后的原文摘录不存在") }
        return updated
    }

    private func storeExtractiveCoverage(_ coverage: String, noteID: String) throws {
        try withStatement("INSERT OR IGNORE INTO extractive_summary_coverage (note_id, coverage_json) VALUES (?,?)") { statement in
            bindText(statement, 1, noteID); bindText(statement, 2, coverage); try stepDone(statement)
        }
    }

    public func extractiveCoverage(noteID: String) throws -> ExtractiveCoverage? {
        try withStatement("SELECT coverage_json FROM extractive_summary_coverage WHERE note_id = ?") { statement in
            bindText(statement, 1, noteID)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return try JSONDecoder().decode(ExtractiveCoverage.self, from: Data(requiredText(statement, 0).utf8))
        }
    }

    /// Returns the exact source strings attached to an extractive summary.
    public func extractiveSummary(noteID: String) throws -> [ExtractiveSource] {
        return try withStatement("SELECT source_id,page_index,page_label,text FROM extractive_summary_sources WHERE note_id = ? ORDER BY source_index ASC") { statement in
            bindText(statement, 1, noteID)
            var result: [ExtractiveSource] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                result.append(ExtractiveSource(
                    id: try requiredText(statement, 0),
                    pageIndex: Int(sqlite3_column_int(statement, 1)),
                    pageLabel: try requiredText(statement, 2),
                    text: try requiredText(statement, 3)
                ))
            }
            try checkLastStep(statement)
            return result
        }
    }

    /// Rehydrates source-only summary messages for the embedded chat view.
    public func extractiveSummaryMessages(paperID: String) throws -> [PaperChatMessage] {
        try withStatement("""
        SELECT id,content,page_label,page_index,created_at,origin_json FROM notes
        WHERE paper_id = ? AND EXISTS (SELECT 1 FROM extractive_summary_sources WHERE note_id = notes.id)
        ORDER BY created_at ASC
        """) { statement in
            bindText(statement, 1, paperID)
            var result: [PaperChatMessage] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                let id = try requiredText(statement, 0)
                result.append(PaperChatMessage(
                    id: id,
                    role: .assistant,
                    text: try requiredText(statement, 1),
                    pageLabel: try requiredText(statement, 2),
                    sourcePageIndex: Int(sqlite3_column_int(statement, 3)),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                    summarySources: try extractiveSummary(noteID: id),
                    summaryNoteID: id,
                    origin: try decodeOrigin(optionalText(statement, 5)),
                    manuallyRecorded: false,
                    sharedWithAI: false
                ))
            }
            try checkLastStep(statement)
            return result
        }
    }

    public func notes(paperID: String) throws -> [ReadingNote] {
        _ = try paper(id: paperID)
        return try withStatement("SELECT id,paper_id,context_id,page_index,page_label,quote,content,source,status,revision,created_at,updated_at,origin_json,kind,discussion_id FROM notes WHERE paper_id = ? ORDER BY page_index ASC, created_at ASC") { statement in
            bindText(statement, 1, paperID)
            var result: [ReadingNote] = []
            while sqlite3_step(statement) == SQLITE_ROW { result.append(try makeNote(statement)) }
            try checkLastStep(statement)
            return result
        }
    }

    public func updateNote(id: String, content: String, status: String, expectedRevision: Int,
                           kind: String? = nil) throws -> ReadingNote {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PaperDeskError.invalid("笔记内容不能为空") }
        guard ["draft", "accepted"].contains(status) else { throw PaperDeskError.invalid("笔记状态只能是 draft 或 accepted") }
        guard let current = try note(id: id) else { throw PaperDeskError.missing("找不到笔记") }
        if try hasExtractiveSummary(noteID: id) {
            throw PaperDeskError.invalid("原文摘录只能删除，不能改写")
        }
        guard current.revision == expectedRevision else { throw PaperDeskError.conflict("笔记已被修改，请重新读取后再保存") }
        let updatedAt = Date()
        try transaction {
            try withStatement("UPDATE notes SET content = ?, status = ?, kind = COALESCE(?, kind), revision = revision + 1, updated_at = ? WHERE id = ? AND revision = ?") { statement in
                bindText(statement, 1, content)
                bindText(statement, 2, status)
                bindOptionalText(statement, 3, kind)
                bindDate(statement, 4, updatedAt)
                bindText(statement, 5, id)
                bindInt(statement, 6, expectedRevision)
                try stepDone(statement)
                guard sqlite3_changes(database) == 1 else {
                    throw PaperDeskError.conflict("笔记已被修改，请重新读取后再保存")
                }
            }
        }
        guard let updated = try note(id: id) else { throw PaperDeskError.missing("保存后的笔记不存在") }
        return updated
    }

    public func deleteNote(id: String) throws {
        guard try note(id: id) != nil else { throw PaperDeskError.missing("找不到笔记") }
        try transaction {
            try withStatement("DELETE FROM notes WHERE id = ?") { statement in bindText(statement, 1, id); try stepDone(statement) }
        }
    }

    public func search(query: String) throws -> [Paper] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try papers() }
        let pattern = "%\(escapeLike(trimmed))%"
        return try withStatement("""
        SELECT DISTINCT p.id,p.title,p.file_name,p.file_hash,p.page_count,p.last_page_index,p.tags_json,p.reading_state,p.bibtex,p.added_at,p.updated_at,p.project_name,p.project_number
        FROM papers p LEFT JOIN notes n ON n.paper_id = p.id
        WHERE p.title LIKE ? ESCAPE '\\' COLLATE NOCASE
           OR p.file_name LIKE ? ESCAPE '\\' COLLATE NOCASE
           OR p.tags_json LIKE ? ESCAPE '\\' COLLATE NOCASE
           OR n.content LIKE ? ESCAPE '\\' COLLATE NOCASE
           OR n.quote LIKE ? ESCAPE '\\' COLLATE NOCASE
        ORDER BY p.updated_at DESC, p.title COLLATE NOCASE ASC
        """) { statement in
            for index in 1...5 { bindText(statement, Int32(index), pattern) }
            var result: [Paper] = []
            while sqlite3_step(statement) == SQLITE_ROW { result.append(try makePaper(statement)) }
            try checkLastStep(statement)
            return result
        }
    }

    // MARK: - Per-paper chat

    public func chatSession(paperID: String) throws -> PaperChatSession {
        try withStatement("SELECT session_json FROM paper_chats WHERE paper_id = ?") { statement in
            bindText(statement, 1, paperID)
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let json = try requiredText(statement, 0)
                return try JSONDecoder().decode(PaperChatSession.self, from: Data(json.utf8))
            case SQLITE_DONE:
                return PaperChatSession()
            default:
                throw PaperDeskError.invalid("无法读取文献对话。")
            }
        }
    }

    public func saveChatSession(_ session: PaperChatSession, paperID: String) throws {
        let data = try JSONEncoder().encode(session)
        let json = String(decoding: data, as: UTF8.self)
        try withStatement("""
        INSERT INTO paper_chats (paper_id, session_json) VALUES (?, ?)
        ON CONFLICT(paper_id) DO UPDATE SET session_json = excluded.session_json
        """) { statement in
            bindText(statement, 1, paperID)
            bindText(statement, 2, json)
            try stepDone(statement)
        }
    }

    // MARK: - Manual answer feedback

    /// Returns the private, reader-entered feedback currently stored for this
    /// paper's archived assistant answers. The feedback is deliberately kept
    /// outside the chat transcript and is never sent to an AI client.
    public func answerFeedback(paperID: String) throws -> [String: AnswerFeedback] {
        let normalizedPaperID = paperID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPaperID.isEmpty else { throw PaperDeskError.invalid("文献 ID 不能为空") }
        _ = try paper(id: normalizedPaperID)
        return try withStatement("""
        SELECT answer_id,rating,comment,updated_at
        FROM answer_feedback
        WHERE paper_id = ?
        ORDER BY updated_at ASC, answer_id ASC
        """) { statement in
            bindText(statement, 1, normalizedPaperID)
            var result: [String: AnswerFeedback] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                let answerID = try requiredText(statement, 0)
                guard let rating = AnswerFeedbackRating(rawValue: try requiredText(statement, 1)) else {
                    throw PaperDeskError.invalid("资料库中的回答评价类型无效")
                }
                result[answerID] = AnswerFeedback(
                    answerID: answerID,
                    rating: rating,
                    comment: try requiredText(statement, 2),
                    updatedAt: date(sqlite3_column_double(statement, 3)))
            }
            try checkLastStep(statement)
            return result
        }
    }

    /// Stores or removes one private rating. A rating can only target an
    /// assistant message already archived for the same paper. The comment is
    /// kept as entered, including line breaks, and is limited to 500
    /// characters. Passing nil removes the row.
    public func setAnswerFeedback(paperID: String, answerID: String,
                                  rating: AnswerFeedbackRating?, comment: String) throws {
        let normalizedPaperID = paperID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAnswerID = answerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPaperID.isEmpty else { throw PaperDeskError.invalid("文献 ID 不能为空") }
        guard !normalizedAnswerID.isEmpty else { throw PaperDeskError.invalid("回答编号不能为空") }
        guard comment.count <= 500 else { throw PaperDeskError.invalid("回答评价不能超过 500 个字符") }
        _ = try paper(id: normalizedPaperID)
        let session = try chatSession(paperID: normalizedPaperID)
        guard session.messages.contains(where: { $0.id == normalizedAnswerID && $0.role == .assistant }) else {
            throw PaperDeskError.missing("找不到这篇文献对应的助手回答")
        }
        try transaction {
            if let rating {
                try withStatement("""
                INSERT INTO answer_feedback (paper_id,answer_id,rating,comment,updated_at)
                VALUES (?,?,?,?,?)
                ON CONFLICT(paper_id,answer_id) DO UPDATE SET
                    rating = excluded.rating,
                    comment = excluded.comment,
                    updated_at = excluded.updated_at
                """) { statement in
                    bindText(statement, 1, normalizedPaperID)
                    bindText(statement, 2, normalizedAnswerID)
                    bindText(statement, 3, rating.rawValue)
                    bindText(statement, 4, comment)
                    bindDate(statement, 5, Date())
                    try stepDone(statement)
                }
            } else {
                try withStatement("DELETE FROM answer_feedback WHERE paper_id = ? AND answer_id = ?") { statement in
                    bindText(statement, 1, normalizedPaperID)
                    bindText(statement, 2, normalizedAnswerID)
                    try stepDone(statement)
                }
            }
        }
    }

    /// Returns the external-client conversations bound to this paper. The
    /// binding table is separate from the chat transcript so changing a
    /// transcript never silently changes the native conversation it belongs
    /// to.
    public func questionBindings(paperID: String) throws -> [QuestionBinding] {
        let normalizedPaperID = paperID.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try paper(id: normalizedPaperID)
        return try withStatement("""
        SELECT paper_id,conversation_id,backend,project_path,external_session_id
        FROM question_bindings
        WHERE paper_id = ?
        ORDER BY updated_at DESC, conversation_id COLLATE NOCASE ASC
        """) { statement in
            bindText(statement, 1, normalizedPaperID)
            var result: [QuestionBinding] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                let backendRaw = try requiredText(statement, 2)
                guard !backendRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw PaperDeskError.invalid("资料库中的对话客户端类型为空")
                }
                result.append(QuestionBinding(
                    paperID: try requiredText(statement, 0),
                    conversationID: try requiredText(statement, 1),
                    backend: backendRaw,
                    projectPath: try requiredText(statement, 3),
                    externalSessionID: try requiredText(statement, 4)
                ))
            }
            try checkLastStep(statement)
            return result
        }
    }

    /// Looks up the paper conversation that owns one native session. Session
    /// identifiers are scoped to their backend and are globally unique across
    /// papers and project paths, so this read is enough to reject an unsafe
    /// pasted-session reuse before launching a question.
    public func questionBinding(backend: String, externalSessionID: String) throws -> QuestionBinding? {
        let normalizedSessionID = externalSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSessionID.isEmpty else { throw PaperDeskError.invalid("外部会话标识不能为空") }
        return try withStatement("""
        SELECT paper_id,conversation_id,backend,project_path,external_session_id
        FROM question_bindings
        WHERE backend = ? AND external_session_id = ?
        LIMIT 1
        """) { statement in
            bindText(statement, 1, backend)
            bindText(statement, 2, normalizedSessionID)
            guard sqlite3_step(statement) == SQLITE_ROW else {
                try checkLastStep(statement)
                return nil
            }
            let backendRaw = try requiredText(statement, 2)
            guard !backendRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PaperDeskError.invalid("资料库中的对话客户端类型为空")
            }
            return QuestionBinding(
                paperID: try requiredText(statement, 0),
                conversationID: try requiredText(statement, 1),
                backend: backendRaw,
                projectPath: try requiredText(statement, 3),
                externalSessionID: try requiredText(statement, 4)
            )
        }
    }

    /// Stores one durable association between a PaperDesk conversation and a
    /// native external-client session. Replaying the exact same binding is
    /// safe. A binding already used by another client/project/session, or a
    /// native session already used by another paper, is never overwritten.
    public func saveQuestionBinding(_ binding: QuestionBinding) throws {
        let paperID = binding.paperID.trimmingCharacters(in: .whitespacesAndNewlines)
        let conversationID = binding.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        let projectPath = binding.projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let externalSessionID = binding.externalSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !paperID.isEmpty else { throw PaperDeskError.invalid("文献 ID 不能为空") }
        guard !conversationID.isEmpty else { throw PaperDeskError.invalid("对话标识不能为空") }
        guard !projectPath.isEmpty else { throw PaperDeskError.invalid("项目路径不能为空") }
        guard !externalSessionID.isEmpty else { throw PaperDeskError.invalid("外部会话标识不能为空") }
        _ = try paper(id: paperID)

        let normalized = QuestionBinding(paperID: paperID, conversationID: conversationID,
                                         backend: binding.backend, projectPath: projectPath,
                                         externalSessionID: externalSessionID)
        let now = Date()
        try transaction {
            let existing: QuestionBinding? = try withStatement("""
            SELECT paper_id,conversation_id,backend,project_path,external_session_id
            FROM question_bindings
            WHERE paper_id = ? AND conversation_id = ?
            """) { statement in
                bindText(statement, 1, normalized.paperID)
                bindText(statement, 2, normalized.conversationID)
                guard sqlite3_step(statement) == SQLITE_ROW else {
                    try checkLastStep(statement)
                    return nil
                }
                let backendRaw = try requiredText(statement, 2)
                guard !backendRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw PaperDeskError.invalid("资料库中的对话客户端类型为空")
                }
                return QuestionBinding(
                    paperID: try requiredText(statement, 0),
                    conversationID: try requiredText(statement, 1),
                    backend: backendRaw,
                    projectPath: try requiredText(statement, 3),
                    externalSessionID: try requiredText(statement, 4)
                )
            }
            if let existing {
                guard existing == normalized else {
                    throw PaperDeskError.conflict("这条 PaperDesk 对话已经绑定了另一个外部会话，不能覆盖")
                }
                // Keep the original association intact while recording that
                // the caller successfully re-confirmed it.
                try withStatement("UPDATE question_bindings SET updated_at = ? WHERE paper_id = ? AND conversation_id = ?") { statement in
                    bindDate(statement, 1, now)
                    bindText(statement, 2, normalized.paperID)
                    bindText(statement, 3, normalized.conversationID)
                    try stepDone(statement)
                }
                return
            }

            // A native session is intentionally unique across papers and
            // project paths. This prevents a stale or copied project from
            // exposing one paper's transcript and reading state through
            // another paper binding.
            let occupied: (paperID: String, conversationID: String)? = try withStatement("""
            SELECT paper_id,conversation_id
            FROM question_bindings
            WHERE backend = ? AND external_session_id = ?
            LIMIT 1
            """) { statement in
                bindText(statement, 1, normalized.backend)
                bindText(statement, 2, normalized.externalSessionID)
                guard sqlite3_step(statement) == SQLITE_ROW else {
                    try checkLastStep(statement)
                    return nil
                }
                return (paperID: try requiredText(statement, 0), conversationID: try requiredText(statement, 1))
            }
            if occupied != nil {
                throw PaperDeskError.conflict("这个外部会话已经绑定到另一篇文献或项目，不能重复使用")
            }

            try withStatement("""
            INSERT INTO question_bindings
                (paper_id,conversation_id,backend,project_path,external_session_id,created_at,updated_at)
            VALUES (?,?,?,?,?,?,?)
            """) { statement in
                bindText(statement, 1, normalized.paperID)
                bindText(statement, 2, normalized.conversationID)
                bindText(statement, 3, normalized.backend)
                bindText(statement, 4, normalized.projectPath)
                bindText(statement, 5, normalized.externalSessionID)
                bindDate(statement, 6, now)
                bindDate(statement, 7, now)
                try stepDone(statement)
            }
        }
    }

    /// Mirrors the title owned by the bound Codex or OpenCode conversation.
    /// The binding is checked before updating so a stale lookup can never
    /// rename a different PaperDesk conversation.
    @discardableResult
    public func synchronizeExternalConversationTitle(binding: QuestionBinding, title: String) throws -> Bool {
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty else { return false }
        _ = try paper(id: binding.paperID)
        guard try questionBinding(backend: binding.backend, externalSessionID: binding.externalSessionID) == binding else {
            throw PaperDeskError.conflict("外部会话绑定已变化，未更新对话标题。")
        }

        return try transaction {
            var session = try chatSession(paperID: binding.paperID)
            var changed = false
            for index in session.messages.indices
            where session.messages[index].conversationID == binding.conversationID && session.messages[index].manuallyRecorded != true {
                if session.messages[index].conversationTitle != normalizedTitle {
                    session.messages[index].conversationTitle = normalizedTitle
                    changed = true
                }
            }
            guard changed else { return false }
            try saveChatSession(session, paperID: binding.paperID)
            return true
        }
    }

    /// Attaches legacy messages that predate conversation tracking to the
    /// explicit conversation ID used for their follow-up turns.
    public func assignLegacyConversationID(paperID: String, messageIDs: [String], conversationID: String) throws {
        _ = try paper(id: paperID)
        let targetID = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetID.isEmpty else { throw PaperDeskError.invalid("对话标识不能为空") }
        let wanted = Set(messageIDs)
        guard !wanted.isEmpty else { return }
        try transaction {
            var session = try chatSession(paperID: paperID)
            var changed = false
            for index in session.messages.indices where wanted.contains(session.messages[index].id) {
                guard session.messages[index].conversationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { continue }
                session.messages[index].conversationID = targetID
                changed = true
            }
            guard changed else { return }
            try saveChatSession(session, paperID: paperID)
        }
    }

    // MARK: - Export and backup

    public func exportMarkdown(paperID: String) throws -> String {
        let paper = try paper(id: paperID)
        let paperNotes = try notes(paperID: paperID)
        var output = "# \(paper.title)\n\n"
        output += "- File: \(paper.fileName)\n- Pages: \(paper.pageCount)\n- Status: \(paper.readingState)\n"
        if !paper.tags.isEmpty { output += "- Tags: \(paper.tags.joined(separator: ", "))\n" }
        if !paper.bibtex.isEmpty { output += "\n```bibtex\n\(paper.bibtex)\n```\n" }
        for note in paperNotes {
            output += "\n## Page \(note.pageLabel.isEmpty ? String(note.pageIndex + 1) : note.pageLabel)\n\n"
            if !note.quote.isEmpty { output += "> \(note.quote.replacingOccurrences(of: "\n", with: "\n> "))\n\n" }
            output += note.content + "\n"
            var metadata = "_Source: \(note.source), status: \(note.status), note ID: \(note.id)"
            if let kind = note.kind, !kind.isEmpty { metadata += ", kind: \(kind)" }
            if let origin = note.origin {
                let name = origin.clientName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let version = origin.clientVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label: String
                switch (name?.isEmpty == false ? name : nil, version?.isEmpty == false ? version : nil) {
                case let (name?, version?): label = "\(name) \(version)"
                case let (name?, nil): label = name
                case let (nil, version?): label = version
                default: label = "unknown client"
                }
                metadata += ", origin: \(label)"
            }
            if let discussionID = note.discussionID, !discussionID.isEmpty { metadata += ", discussion: \(discussionID)" }
            output += "\n\(metadata)_\n"
        }
        return output
    }

    public func backup(to destination: URL) throws {
        let target = destination.standardizedFileURL
        let sourcePath = rootURL.path
        let targetPath = target.path
        guard targetPath != sourcePath,
              !targetPath.hasPrefix(sourcePath + "/"),
              !sourcePath.hasPrefix(targetPath + "/") else {
            throw PaperDeskError.invalid("备份目录不能包含资料库，也不能位于资料库内部")
        }
        if fileManager.fileExists(atPath: target.path) {
            let targetValues = try target.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard targetValues.isSymbolicLink != true else { throw PaperDeskError.invalid("备份目标不能是符号链接") }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue else { throw PaperDeskError.invalid("备份目标必须是目录") }
            guard (try fileManager.contentsOfDirectory(atPath: target.path)).isEmpty else { throw PaperDeskError.invalid("备份目标必须为空目录") }
        }
        let parent = target.deletingLastPathComponent()
        // An alias in a parent component can otherwise place staging inside
        // pdfs/ or contexts/ and cause the backup to copy itself recursively.
        // Check an existing ancestor even when the destination is new.
        var ancestor = parent
        while !fileManager.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            ancestor.deleteLastPathComponent()
        }
        var relationship: FileManager.URLRelationship = .other
        try fileManager.getRelationship(&relationship, ofDirectoryAt: rootURL.resolvingSymlinksInPath(),
                                        toItemAt: ancestor.resolvingSymlinksInPath())
        guard relationship == .other else {
            throw PaperDeskError.invalid("备份目录不能位于资料库内部")
        }
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".paperdesk-backup-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
        try setPrivateDirectory(stage)
        var succeeded = false
        var parkedTarget: URL?
        defer {
            if !succeeded {
                try? fileManager.removeItem(at: stage)
                if let parkedTarget, !fileManager.fileExists(atPath: target.path) {
                    try? fileManager.moveItem(at: parkedTarget, to: target)
                }
            } else if let parkedTarget {
                // An open directory handle may still receive new files. Never
                // recursively delete a destination supplied by the user.
                _ = Darwin.rmdir(parkedTarget.path)
            }
        }
        do {
            try copyDatabase(to: stage.appendingPathComponent("library.sqlite"))
            try copyDirectory(pdfsURL, to: stage.appendingPathComponent("pdfs", isDirectory: true))
            try copyDirectory(contextsURL, to: stage.appendingPathComponent("contexts", isDirectory: true))
            if fileManager.fileExists(atPath: target.path) {
                // The caller supplied an empty directory. Park it briefly so the
                // completed staging tree can be installed with one directory move;
                // this avoids leaving a plausible-looking partial backup on error.
                let parked = parent.appendingPathComponent(".paperdesk-empty-\(UUID().uuidString)", isDirectory: true)
                try fileManager.moveItem(at: target, to: parked)
                parkedTarget = parked
                let values = try parked.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isDirectory == true, values.isSymbolicLink != true,
                      try fileManager.contentsOfDirectory(atPath: parked.path).isEmpty else {
                    throw PaperDeskError.invalid("备份过程中目标目录已更改，请重新选择空目录")
                }
            }
            try fileManager.moveItem(at: stage, to: target)
            succeeded = true
        } catch {
            throw PaperDeskError.invalid("备份失败：\(error.localizedDescription)")
        }
    }

    // MARK: - SQLite setup

    private func migrate() throws {
        try execute("CREATE TABLE IF NOT EXISTS schema_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try execute("""
        CREATE TABLE IF NOT EXISTS papers (
            id TEXT PRIMARY KEY NOT NULL,
            title TEXT NOT NULL,
            file_name TEXT NOT NULL,
            file_hash TEXT NOT NULL UNIQUE,
            page_count INTEGER NOT NULL CHECK(page_count > 0),
            last_page_index INTEGER NOT NULL DEFAULT 0 CHECK(last_page_index >= 0),
            tags_json TEXT NOT NULL DEFAULT '[]',
            reading_state TEXT NOT NULL DEFAULT 'unread',
            bibtex TEXT NOT NULL DEFAULT '',
            added_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            project_name TEXT NOT NULL DEFAULT '',
            project_number INTEGER
        )
        """)
        // At most one durable unread marker is kept for each paper and write
        // kind. Older libraries start empty; foreign-key cleanup follows the
        // paper when it is deleted.
        try execute("""
        CREATE TABLE IF NOT EXISTS reader_unread_writes (
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            kind TEXT NOT NULL CHECK(kind IN ('discussion','goal')),
            PRIMARY KEY (paper_id, kind)
        )
        """)
        try addColumnIfMissing("papers", name: "project_name", declaration: "TEXT NOT NULL DEFAULT ''")
        try addColumnIfMissing("papers", name: "project_number", declaration: "INTEGER")
        try ensureProjectNumbersInTransaction()
        try execute("""
        CREATE TABLE IF NOT EXISTS paper_project_contacts (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            document_hash TEXT NOT NULL,
            last_contact REAL NOT NULL
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS contexts (
            id TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            document_hash TEXT NOT NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            page_label TEXT NOT NULL,
            text TEXT NOT NULL,
            regions_json TEXT NOT NULL,
            image_relative_path TEXT,
            created_at REAL NOT NULL
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS notes (
            id TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            context_id TEXT REFERENCES contexts(id) ON DELETE SET NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            page_label TEXT NOT NULL,
            quote TEXT NOT NULL,
            content TEXT NOT NULL,
            source TEXT NOT NULL,
            status TEXT NOT NULL,
            revision INTEGER NOT NULL CHECK(revision > 0),
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            idempotency_key TEXT UNIQUE,
            request_payload TEXT NOT NULL,
            origin_json TEXT,
            kind TEXT,
            discussion_id TEXT
        )
        """)
        // Existing libraries were created before provenance and note-kind
        // tracking existed. SQLite has no portable `ADD COLUMN IF NOT EXISTS`,
        // so inspect the table first and add only the missing columns.
        try addColumnIfMissing("notes", name: "origin_json", declaration: "TEXT")
        try addColumnIfMissing("notes", name: "kind", declaration: "TEXT")
        try addColumnIfMissing("notes", name: "discussion_id", declaration: "TEXT")
        try execute("CREATE INDEX IF NOT EXISTS notes_paper_index ON notes(paper_id, page_index, created_at)")
        try execute("CREATE INDEX IF NOT EXISTS contexts_paper_index ON contexts(paper_id, page_index)")
        try execute("""
        CREATE TABLE IF NOT EXISTS reading_states (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            document_hash TEXT NOT NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            visible_regions_json TEXT NOT NULL,
            selections_json TEXT NOT NULL,
            next_label INTEGER NOT NULL CHECK(next_label >= 0),
            updated_at REAL NOT NULL,
            focused_context_id TEXT
        )
        """)
        try addColumnIfMissing("reading_states", name: "focused_context_id", declaration: "TEXT")
        try execute("""
        CREATE TABLE IF NOT EXISTS reading_snapshots (
            id TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            document_hash TEXT NOT NULL,
            state_json TEXT NOT NULL,
            reading_goal TEXT NOT NULL,
            created_at REAL NOT NULL
        )
        """)
        try addColumnIfMissing("reading_snapshots", name: "goal_link_json", declaration: "TEXT")
        try addColumnIfMissing("reading_snapshots", name: "suggestion_goal_link_json", declaration: "TEXT")
        try addColumnIfMissing("reading_snapshots", name: "external_turn_json", declaration: "TEXT")
        try execute("CREATE INDEX IF NOT EXISTS reading_snapshots_paper_index ON reading_snapshots(paper_id, created_at)")
        try execute("""
        CREATE TABLE IF NOT EXISTS external_reading_turn_completions (
            turn_id TEXT PRIMARY KEY,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS external_note_requests (
            tool TEXT NOT NULL,
            request_key TEXT NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            fingerprint TEXT NOT NULL,
            note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
            snapshot_id TEXT,
            PRIMARY KEY (tool, request_key)
        )
        """)
        // Goal sessions are stored as versioned JSON so adding a progress
        // field does not require a destructive migration. Links stay in a
        // separate table because one goal can span several papers.
        try execute("""
        CREATE TABLE IF NOT EXISTS reading_goals (
            id TEXT PRIMARY KEY NOT NULL,
            title TEXT NOT NULL,
            source_json TEXT NOT NULL,
            created_at REAL NOT NULL,
            session_json TEXT NOT NULL,
            active INTEGER NOT NULL DEFAULT 0 CHECK(active IN (0,1))
        )
        """)
        // Older builds allowed only one active goal in the whole library.
        // Replace that index in place so each paper can retain its own focus.
        // The source JSON is written by ReadingGoalSource and always carries
        // the stable `paperID` key. Existing active rows are preserved.
        try execute("DROP INDEX IF EXISTS reading_goals_active_unique")
        try execute("DROP INDEX IF EXISTS reading_goals_active_paper_unique")
        try execute("CREATE UNIQUE INDEX IF NOT EXISTS reading_goals_active_paper_unique ON reading_goals(json_extract(source_json, '$.paperID')) WHERE active = 1")
        // A pre-goal motivation is a small durable draft, separate from a
        // formal goal session. It survives an interrupted proposal flow and
        // is scoped to one paper, so it cannot leak across documents.
        try execute("""
        CREATE TABLE IF NOT EXISTS reading_goal_motivations (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            motivation TEXT NOT NULL,
            updated_at REAL NOT NULL
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS reading_final_task_drafts (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            draft_json TEXT NOT NULL
        )
        """)
        // Pending child-goal proposals are separate from the one-per-paper
        // final-task draft.  Their parent goal may live in another paper, so
        // the durable payload is kept as versioned JSON and the creation
        // timestamp supplies a stable order for the inline review panel.
        try execute("""
        CREATE TABLE IF NOT EXISTS reading_goal_proposals (
            proposal_id TEXT PRIMARY KEY NOT NULL,
            draft_json TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        )
        """)
        try execute("CREATE INDEX IF NOT EXISTS reading_goal_proposals_order_index ON reading_goal_proposals(created_at, proposal_id)")
        try execute("""
        CREATE TABLE IF NOT EXISTS reading_goal_links (
            goal_id TEXT NOT NULL REFERENCES reading_goals(id) ON DELETE CASCADE,
            task_id TEXT,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            message_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY(paper_id, message_id)
        )
        """)
        try execute("CREATE INDEX IF NOT EXISTS reading_goal_links_goal_index ON reading_goal_links(goal_id, created_at)")
        try execute("""
        CREATE TABLE IF NOT EXISTS note_contexts (
            note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
            context_id TEXT NOT NULL REFERENCES contexts(id) ON DELETE CASCADE,
            context_index INTEGER NOT NULL CHECK(context_index >= 0),
            PRIMARY KEY(note_id, context_id),
            UNIQUE(note_id, context_index)
        )
        """)
        try execute("CREATE INDEX IF NOT EXISTS note_contexts_note_index ON note_contexts(note_id, context_index)")
        try execute("""
        CREATE TABLE IF NOT EXISTS discussion_requests (
            idempotency_key TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            payload TEXT NOT NULL,
            response_id TEXT NOT NULL
        )
        """)
        // Per-answer citation footnotes. Numbers restart with every frozen
        // snapshot so one answer always cites 1…n.
        try execute("""
        CREATE TABLE IF NOT EXISTS snapshot_citations (
            snapshot_id TEXT NOT NULL REFERENCES reading_snapshots(id) ON DELETE CASCADE,
            context_id TEXT NOT NULL REFERENCES contexts(id) ON DELETE CASCADE,
            number INTEGER NOT NULL CHECK(number > 0),
            created_at REAL NOT NULL,
            PRIMARY KEY(snapshot_id, context_id),
            UNIQUE(snapshot_id, number)
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS extractive_summary_sources (
            note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
            source_index INTEGER NOT NULL CHECK(source_index >= 0),
            source_id TEXT NOT NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            page_label TEXT NOT NULL,
            text TEXT NOT NULL,
            PRIMARY KEY(note_id, source_index),
            UNIQUE(note_id, source_id)
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS paper_references (
            id TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            label TEXT NOT NULL,
            entry_index INTEGER NOT NULL CHECK(entry_index >= 0),
            authors TEXT,
            first_author TEXT,
            title TEXT,
            year INTEGER,
            venue TEXT,
            doi TEXT,
            arxiv_id TEXT,
            url TEXT,
            bibtex TEXT,
            raw_text TEXT NOT NULL,
            status TEXT NOT NULL,
            source TEXT NOT NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            page_label TEXT NOT NULL,
            parser_version INTEGER NOT NULL,
            fingerprint TEXT,
            verified_at REAL,
            verified_by TEXT,
            evidence_url TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        )
        """)
        try execute("CREATE INDEX IF NOT EXISTS paper_references_paper_index ON paper_references(paper_id, entry_index)")
        try execute("CREATE INDEX IF NOT EXISTS paper_references_label_index ON paper_references(paper_id, label COLLATE NOCASE)")
        try execute("CREATE UNIQUE INDEX IF NOT EXISTS paper_references_fingerprint_unique ON paper_references(paper_id, fingerprint) WHERE fingerprint IS NOT NULL")
        try execute("""
        CREATE TABLE IF NOT EXISTS paper_reference_index (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            state TEXT NOT NULL,
            parser_version INTEGER NOT NULL,
            heading_page_index INTEGER,
            entry_count INTEGER NOT NULL DEFAULT 0,
            indexed_at REAL,
            error TEXT
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS paper_chats (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            session_json TEXT NOT NULL
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS extractive_summary_coverage (
            note_id TEXT PRIMARY KEY NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
            coverage_json TEXT NOT NULL
        )
        """)
        // A binding is deliberately kept outside paper_chats: the transcript
        // can be edited or imported without changing which native external
        // conversation owns future questions. The native session key is
        // unique across papers to avoid accidentally sharing one session's
        // context with another document.
        try execute("""
        CREATE TABLE IF NOT EXISTS question_bindings (
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            conversation_id TEXT NOT NULL,
            backend TEXT NOT NULL CHECK(backend IN ('codex','opencode')),
            project_path TEXT NOT NULL,
            external_session_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY(paper_id, conversation_id),
            UNIQUE(backend, external_session_id)
        )
        """)
        try execute("CREATE INDEX IF NOT EXISTS question_bindings_paper_index ON question_bindings(paper_id, updated_at DESC, conversation_id COLLATE NOCASE)")
        // Keep the privacy boundary explicit even if a database was created
        // by an intermediate build whose table declaration used a weaker
        // project-scoped uniqueness rule.
        try execute("CREATE UNIQUE INDEX IF NOT EXISTS question_bindings_backend_session_unique ON question_bindings(backend, external_session_id)")
        // Manual answer ratings live in their own table so they never enter
        // the chat JSON or an AI request. The foreign key removes them with
        // the paper, and the SQLite backup API copies this table together
        // with the rest of the database.
        try execute("""
        CREATE TABLE IF NOT EXISTS answer_feedback (
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            answer_id TEXT NOT NULL,
            rating TEXT NOT NULL CHECK(rating IN ('helpful','blocked')),
            comment TEXT NOT NULL DEFAULT '',
            updated_at REAL NOT NULL,
            PRIMARY KEY (paper_id, answer_id)
        )
        """)
        try execute("CREATE INDEX IF NOT EXISTS answer_feedback_paper_index ON answer_feedback(paper_id, updated_at ASC, answer_id ASC)")
        try execute("PRAGMA user_version = \(Self.currentSchemaVersion)")
    }

    private func checkSchemaVersion() throws {
        let version = try schemaVersion()
        guard version <= Self.currentSchemaVersion else {
            throw PaperDeskError.conflict("资料库版本 \(version) 高于当前应用支持的版本 \(Self.currentSchemaVersion)，请先升级 PaperDesk。")
        }
    }

    private func schemaVersion() throws -> Int {
        try withStatement("PRAGMA user_version") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw PaperDeskError.invalid("无法读取资料库版本")
            }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    private func execute(_ sql: String) throws {
        guard let database else { throw PaperDeskError.invalid("资料库未连接") }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorMessage)
            throw PaperDeskError.invalid("资料库操作失败：\(message)")
        }
    }

    private func addColumnIfMissing(_ table: String, name: String, declaration: String) throws {
        let exists = try withStatement("PRAGMA table_info(\(table))") { statement in
            var found = false
            while sqlite3_step(statement) == SQLITE_ROW {
                if optionalText(statement, 1) == name { found = true; break }
            }
            return found
        }
        guard !exists else { return }
        // Table and column names are fixed call-site constants, not user data.
        try execute("ALTER TABLE \(table) ADD COLUMN \(name) \(declaration)")
    }

    private struct ProjectNumberRow {
        let id: String
        let addedAt: Double
        let number: Int?
    }

    /// Repairs databases created before project numbers existed. Rows are
    /// ordered by their original import timestamp and paper ID, so the first
    /// migration gives the same numbers on every machine. The high-water mark
    /// lives outside `papers`; deleting a row therefore never frees its
    /// number, even after reopening or restoring the database.
    private func ensureProjectNumbersInTransaction() throws {
        let rows = try withStatement("SELECT id,added_at,project_number FROM papers") { statement in
            var result: [ProjectNumberRow] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                let number = sqlite3_column_type(statement, 2) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(statement, 2))
                result.append(ProjectNumberRow(id: try requiredText(statement, 0),
                                               addedAt: sqlite3_column_double(statement, 1),
                                               number: number))
            }
            try checkLastStep(statement)
            return result
        }

        let stableOrder = rows.sorted {
            if $0.addedAt != $1.addedAt { return $0.addedAt < $1.addedAt }
            return $0.id < $1.id
        }
        var used = Set<Int>()
        var maximum = 0
        var missing: [ProjectNumberRow] = []
        for row in stableOrder {
            guard let number = row.number, number > 0, used.insert(number).inserted else {
                missing.append(row)
                continue
            }
            maximum = max(maximum, number)
        }

        let storedNext = try projectNumberCounter()
        var next = max(1, max(storedNext, maximum == Int.max ? Int.max : maximum + 1))
        for row in missing {
            guard next > 0, next < Int.max else {
                throw PaperDeskError.invalid("文献项目编号已用尽")
            }
            try withStatement("UPDATE papers SET project_number = ? WHERE id = ?") { statement in
                bindInt64(statement, 1, next)
                bindText(statement, 2, row.id)
                try stepDone(statement)
            }
            used.insert(next)
            next += 1
        }

        let highWaterMark = max(next, maximum == Int.max ? Int.max : maximum + 1)
        try saveProjectNumberCounter(highWaterMark)
        try execute("CREATE UNIQUE INDEX IF NOT EXISTS papers_project_number_unique ON papers(project_number) WHERE project_number IS NOT NULL")
    }

    /// Allocates one number. The caller must already be inside a write
    /// transaction so the counter update and paper insertion commit together.
    private func allocateProjectNumber() throws -> Int {
        let storedNext = try projectNumberCounter()
        let maximum = try maximumProjectNumber()
        let next = max(storedNext, maximum == Int.max ? Int.max : maximum + 1)
        guard next > 0, next < Int.max else { throw PaperDeskError.invalid("文献项目编号已用尽") }
        try saveProjectNumberCounter(next + 1)
        return next
    }

    private func maximumProjectNumber() throws -> Int {
        try withStatement("SELECT MAX(project_number) FROM papers") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                try checkLastStep(statement)
                return 0
            }
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return 0 }
            return max(0, Int(sqlite3_column_int64(statement, 0)))
        }
    }

    private func projectNumberCounter() throws -> Int {
        try withStatement("SELECT value FROM schema_meta WHERE key = ?") { statement in
            bindText(statement, 1, "next_project_number")
            guard sqlite3_step(statement) == SQLITE_ROW else {
                try checkLastStep(statement)
                return 1
            }
            guard let raw = optionalText(statement, 0), let value = Int(raw), value > 0 else {
                return 1
            }
            return value
        }
    }

    private func saveProjectNumberCounter(_ value: Int) throws {
        try withStatement("""
            INSERT INTO schema_meta (key,value) VALUES (?,?)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value
            """) { statement in
            bindText(statement, 1, "next_project_number")
            bindText(statement, 2, String(value))
            try stepDone(statement)
        }
    }

    /// Records one bounded unread marker. The caller must already be inside
    /// the transaction that commits the corresponding external write.
    private func markReaderWriteUnreadInTransaction(_ kind: ReaderWriteKind, paperID: String) throws {
        try withStatement("INSERT OR IGNORE INTO reader_unread_writes (paper_id,kind) VALUES (?,?)") { statement in
            bindText(statement, 1, paperID)
            bindText(statement, 2, kind.rawValue)
            try stepDone(statement)
        }
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        if let database, sqlite3_get_autocommit(database) == 0 {
            try execute("SAVEPOINT paperdesk_write")
            do {
                let value = try body()
                try execute("RELEASE paperdesk_write")
                return value
            } catch {
                try? execute("ROLLBACK TO paperdesk_write")
                try? execute("RELEASE paperdesk_write")
                throw error
            }
        }
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard let database else { throw PaperDeskError.invalid("资料库未连接") }
        var statement: OpaquePointer?
        let preparation = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard preparation == SQLITE_OK, let statement else { throw PaperDeskError.invalid("资料库语句无法准备：\(String(cString: sqlite3_errmsg(database)))") }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "资料库写入失败"
            throw PaperDeskError.invalid("资料库写入失败：\(message)")
        }
    }

    private func checkLastStep(_ statement: OpaquePointer) throws {
        let result = sqlite3_errcode(database)
        guard result == SQLITE_OK || result == SQLITE_DONE || result == SQLITE_ROW else {
            throw PaperDeskError.invalid("资料库读取失败：\(database.map { String(cString: sqlite3_errmsg($0)) } ?? "未知错误")")
        }
    }

    // MARK: - Row mapping and queries

    private func paper(withID id: String) throws -> Paper? {
        try withStatement("SELECT id,title,file_name,file_hash,page_count,last_page_index,tags_json,reading_state,bibtex,added_at,updated_at,project_name,project_number FROM papers WHERE id = ?") { statement in
            bindText(statement, 1, id); guard sqlite3_step(statement) == SQLITE_ROW else { return nil }; return try makePaper(statement)
        }
    }

    private func paper(withFileHash hash: String) throws -> Paper? {
        try withStatement("SELECT id,title,file_name,file_hash,page_count,last_page_index,tags_json,reading_state,bibtex,added_at,updated_at,project_name,project_number FROM papers WHERE file_hash = ?") { statement in
            bindText(statement, 1, hash); guard sqlite3_step(statement) == SQLITE_ROW else { return nil }; return try makePaper(statement)
        }
    }

    private func makePaper(_ statement: OpaquePointer) throws -> Paper {
        let rawProjectName = optionalText(statement, 11)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let projectNumber = sqlite3_column_type(statement, 12) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 12))
        return Paper(id: try requiredText(statement, 0), title: try requiredText(statement, 1), fileName: try requiredText(statement, 2), fileHash: try requiredText(statement, 3), pageCount: Int(sqlite3_column_int(statement, 4)), lastPageIndex: Int(sqlite3_column_int(statement, 5)), tags: try decodeTags(requiredText(statement, 6)), readingState: try requiredText(statement, 7), bibtex: try requiredText(statement, 8), projectName: rawProjectName.isEmpty ? nil : rawProjectName, projectNumber: projectNumber, addedAt: date(sqlite3_column_double(statement, 9)), updatedAt: date(sqlite3_column_double(statement, 10)))
    }

    private func makeContext(_ statement: OpaquePointer) throws -> ContextSnapshot {
        ContextSnapshot(id: try requiredText(statement, 0), paperID: try requiredText(statement, 1), documentHash: try requiredText(statement, 2), pageIndex: Int(sqlite3_column_int(statement, 3)), pageLabel: try requiredText(statement, 4), text: try requiredText(statement, 5), regions: try decodeRegions(requiredText(statement, 6)), imageRelativePath: optionalText(statement, 7), createdAt: date(sqlite3_column_double(statement, 8)))
    }

    private func makeNote(_ statement: OpaquePointer) throws -> ReadingNote {
        ReadingNote(id: try requiredText(statement, 0), paperID: try requiredText(statement, 1), contextID: optionalText(statement, 2), pageIndex: Int(sqlite3_column_int(statement, 3)), pageLabel: try requiredText(statement, 4), quote: try requiredText(statement, 5), content: try requiredText(statement, 6), source: try requiredText(statement, 7), status: try requiredText(statement, 8), revision: Int(sqlite3_column_int(statement, 9)), createdAt: date(sqlite3_column_double(statement, 10)), updatedAt: date(sqlite3_column_double(statement, 11)), origin: try decodeOrigin(optionalText(statement, 12)), kind: optionalText(statement, 13), discussionID: optionalText(statement, 14))
    }

    private struct StoredNote { let note: ReadingNote; let requestPayload: String }
    private func hasExtractiveSummary(noteID: String) throws -> Bool {
        try withStatement("SELECT 1 FROM extractive_summary_sources WHERE note_id = ? LIMIT 1") { statement in
            bindText(statement, 1, noteID)
            return sqlite3_step(statement) == SQLITE_ROW
        }
    }

    private func note(id: String) throws -> ReadingNote? {
        try withStatement("SELECT id,paper_id,context_id,page_index,page_label,quote,content,source,status,revision,created_at,updated_at,origin_json,kind,discussion_id FROM notes WHERE id = ?") { statement in
            bindText(statement, 1, id); guard sqlite3_step(statement) == SQLITE_ROW else { return nil }; return try makeNote(statement)
        }
    }
    private func note(idempotencyKey: String) throws -> StoredNote? {
        try withStatement("SELECT id,paper_id,context_id,page_index,page_label,quote,content,source,status,revision,created_at,updated_at,origin_json,kind,discussion_id,request_payload FROM notes WHERE idempotency_key = ?") { statement in
            bindText(statement, 1, idempotencyKey); guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return StoredNote(note: try makeNote(statement), requestPayload: try requiredText(statement, 15))
        }
    }

    // MARK: - Files and serialization

    private func isPDF(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        return try handle.read(upToCount: 5) == Data("%PDF-".utf8)
    }

    private func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hasher = SHA256(); while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func safeRelativeURL(_ relative: String) throws -> URL {
        let candidate = rootURL.appendingPathComponent(relative).standardizedFileURL
        guard candidate.path.hasPrefix(rootURL.path + "/") else { throw PaperDeskError.invalid("路径超出资料库范围") }
        return candidate
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        try setPrivateFile(temporary)
        try? fileManager.removeItem(at: destination)
        try fileManager.moveItem(at: temporary, to: destination)
        try setPrivateFile(destination)
    }

    private func copyDirectory(_ source: URL, to destination: URL) throws {
        guard fileManager.fileExists(atPath: source.path) else { return }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        try setPrivateDirectory(destination)
        for item in try fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            let copy = destination.appendingPathComponent(item.lastPathComponent)
            try fileManager.copyItem(at: item, to: copy)
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: copy.path, isDirectory: &isDirectory), isDirectory.boolValue {
                try setPrivateDirectory(copy)
            } else {
                try setPrivateFile(copy)
            }
        }
    }

    private func setPrivateDirectory(_ url: URL) throws {
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func setPrivateFile(_ url: URL) throws {
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func copyDatabase(to destination: URL) throws {
        guard let database else { throw PaperDeskError.invalid("资料库未连接") }
        var target: OpaquePointer?
        guard sqlite3_open_v2(destination.path, &target, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let target else {
            if let target { sqlite3_close(target) }
            throw PaperDeskError.invalid("无法创建备份资料库")
        }
        defer { sqlite3_close(target) }
        guard let backup = sqlite3_backup_init(target, "main", database, "main") else { throw PaperDeskError.invalid("无法开始资料库备份") }
        let result = sqlite3_backup_step(backup, -1)
        let finishResult = sqlite3_backup_finish(backup)
        guard result == SQLITE_DONE, finishResult == SQLITE_OK else { throw PaperDeskError.invalid("SQLite 一致性备份失败") }
        try setPrivateFile(destination)
    }

    private func encodeTags(_ tags: [String]) throws -> String { String(decoding: try JSONEncoder().encode(tags), as: UTF8.self) }
    private func decodeTags(_ value: String) throws -> [String] { try JSONDecoder().decode([String].self, from: Data(value.utf8)) }
    private func encodeRegions(_ regions: [PageRegion]) throws -> String { String(decoding: try JSONEncoder().encode(regions), as: UTF8.self) }
    private func decodeRegions(_ value: String) throws -> [PageRegion] { try JSONDecoder().decode([PageRegion].self, from: Data(value.utf8)) }
    private func encodeOrigin(_ origin: RecordOrigin?) throws -> String? {
        guard let origin = normalizedOrigin(origin) else { return nil }
        return String(decoding: try JSONEncoder().encode(origin), as: UTF8.self)
    }
    private func decodeOrigin(_ value: String?) throws -> RecordOrigin? {
        guard let value, !value.isEmpty else { return nil }
        return normalizedOrigin(try JSONDecoder().decode(RecordOrigin.self, from: Data(value.utf8)))
    }
    private func normalizedOrigin(_ origin: RecordOrigin?) -> RecordOrigin? {
        guard let origin else { return nil }
        let name = origin.clientName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = origin.clientVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name?.isEmpty == false || version?.isEmpty == false else { return nil }
        return RecordOrigin(clientName: name?.isEmpty == false ? name : nil,
                            clientVersion: version?.isEmpty == false ? version : nil)
    }
    private func extractiveContent(_ sources: [ExtractiveSource]) -> String {
        sources.map { "PDF 第 \($0.pageIndex + 1) 页\n\($0.text)" }.joined(separator: "\n\n")
    }
    private func notePayload(_ note: ReadingNote) throws -> String {
        var object: [String: Any] = ["paperID": note.paperID, "contextID": note.contextID ?? "", "pageIndex": String(note.pageIndex), "pageLabel": note.pageLabel, "quote": note.quote, "content": note.content, "source": note.source, "status": note.status]
        if let origin = normalizedOrigin(note.origin) {
            var originObject: [String: String] = [:]
            if let clientName = origin.clientName { originObject["clientName"] = clientName }
            if let clientVersion = origin.clientVersion { originObject["clientVersion"] = clientVersion }
            object["origin"] = originObject
        }
        if let kind = note.kind { object["kind"] = kind }
        if let discussionID = note.discussionID { object["discussionID"] = discussionID }
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    private func normalizedKey(_ key: String?) -> String? {
        guard let key else { return nil }
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }
    private func normalizedConversationIdentifier(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }
    private func uniqueStrings(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
    private func escapeLike(_ value: String) -> String { value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") }

    private func date(_ value: Double) -> Date { Date(timeIntervalSince1970: value) }
    private func bindDate(_ statement: OpaquePointer, _ index: Int32, _ value: Date) { sqlite3_bind_double(statement, index, value.timeIntervalSince1970) }
    private func bindInt(_ statement: OpaquePointer, _ index: Int32, _ value: Int) { sqlite3_bind_int(statement, index, Int32(clamping: value)) }
    private func bindInt64(_ statement: OpaquePointer, _ index: Int32, _ value: Int) { sqlite3_bind_int64(statement, index, sqlite3_int64(value)) }
    private func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String) { sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT) }
    private func bindOptionalText(_ statement: OpaquePointer, _ index: Int32, _ value: String?) { if let value { bindText(statement, index, value) } else { sqlite3_bind_null(statement, index) } }
    private func requiredText(_ statement: OpaquePointer, _ index: Int32) throws -> String { guard let value = sqlite3_column_text(statement, index) else { throw PaperDeskError.invalid("资料库字段为空") }; return String(cString: value) }
    private func optionalText(_ statement: OpaquePointer, _ index: Int32) -> String? { guard let value = sqlite3_column_text(statement, index) else { return nil }; return String(cString: value) }
    private func secureFileName(_ value: String) -> String { value.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression) }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

