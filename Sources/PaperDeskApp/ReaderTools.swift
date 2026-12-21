import CryptoKit
import Foundation
import PDFKit
import PaperDeskCore
import PaperDeskStorage

/// Operations exposed to the Codex MCP process.
///
/// A bound MCP process carries one paper ID and one PDF hash. Every operation
/// checks both values before reading or writing local data. An unbound process
/// keeps the legacy behaviour and follows the paper currently open in the
/// reader.
@MainActor
final class ReaderTools {
    private let model: AppModel
    private var boundPaperID: String?
    private var boundDocumentHash: String?
    /// Attribution supplied by the MCP transport, never by a model tool
    /// argument. It is scoped to one bridge request in `handle` so one
    /// client's label cannot leak into a later connection.
    private var clientOrigin: RecordOrigin?
    /// The transport's connection ID is the default group for a new chat.
    /// A follow-up can continue a previously archived answer after reconnecting.
    private var clientConversationID: String?
    /// PID supplied by the transport, used to distinguish two helpers that
    /// happen to share a client label while their parent process is changing.
    private var clientProcessID: Int32?
    private var pendingQuestion: PendingPaperQuestion?

    init(model: AppModel, boundPaperID: String? = nil, boundDocumentHash: String? = nil,
         clientOrigin: RecordOrigin? = nil, clientConversationID: String? = nil) {
        self.model = model
        self.boundPaperID = boundPaperID
        self.boundDocumentHash = boundDocumentHash
        self.clientOrigin = clientOrigin
        self.clientConversationID = clientConversationID
    }

    func handleWithProgress(_ request: BridgeRequest) async -> BridgeResponse {
        guard let requestID = request.arguments["_question_request"].stringValue,
              let question = model.questions.request(id: requestID),
              question.paperID == request.arguments["_bound_paper_id"].stringValue,
              question.documentHash == request.arguments["_bound_document_hash"].stringValue else {
            return await handleBridgeRequest(request)
        }
        let activity = model.questions.beginReaderActivity(request.method, requestID: requestID)
        if activity != nil { await Task.yield() }
        let response = await handleBridgeRequest(request)
        if let activity {
            model.questions.endReaderActivity(activity, requestID: requestID, result: response.result)
        } else if request.method == "__mcp_client_connected", response.result?["isError"].boolValue != true {
            model.questions.receiveClientEvent(.connected, requestID: requestID)
        }
        return response
    }

    private func handleBridgeRequest(_ request: BridgeRequest) async -> BridgeResponse {
        if request.method == MCPProtocol.importReferencePaperTool {
            return await handleReferenceImport(request, download: ReferencePDFDownload.download)
        }
        return handle(request)
    }

    func handleReferenceImport(_ request: BridgeRequest,
                               download: (URL) async throws -> URL) async -> BridgeResponse {
        // Keep the request's binding private to this operation while the
        // network fetch suspends and other tools continue to use the reader.
        let args = request.arguments
        let reader = ReaderTools(model: model, boundPaperID: args["_bound_paper_id"].stringValue ?? boundPaperID,
            boundDocumentHash: args["_bound_document_hash"].stringValue ?? boundDocumentHash)
        let requestID = args["_question_request"].stringValue
        do {
            let snapshotID = try required("snapshot_id", args, maximum: 512)
            guard let snapshot = try model.store.readingSnapshot(id: snapshotID) else {
                throw PaperDeskError.missing(L("请先获取本轮阅读状态。", "Capture the reading state for this turn first."))
            }
            let paper = try reader.resolveCurrentPaper(id: snapshot.state.paperID)
            guard paper.fileHash == snapshot.state.documentHash else {
                throw PaperDeskError.conflict(L("来源论文的 PDF 版本已变化。", "The source PDF version changed."))
            }
            let referenceID = try required("reference_id", args, maximum: 512)
            func checkPendingRequest() throws {
                guard let requestID else { return }
                guard let pending = model.questions.request(id: requestID),
                      pending.paperID == paper.id, pending.documentHash == paper.fileHash,
                      pending.snapshot.id == snapshotID,
                      pending.referenceImportID == nil || pending.referenceImportID == referenceID else {
                    throw PaperDeskError.conflict(L("请使用这次请求指定的引用和阅读状态。",
                                                    "Use the reference and reading state for this request."))
                }
            }
            try checkPendingRequest()
            guard let reference = try model.store.reference(id: referenceID), reference.paperID == paper.id else {
                throw PaperDeskError.missing(L("这条参考文献不属于来源论文。", "The reference does not belong to the source paper."))
            }
            guard let pageIndex = args["citation_page_index"].intValue, (0..<paper.pageCount).contains(pageIndex) else {
                throw PaperDeskError.invalid(L("请提供正文实际引用所在的 PDF 页码。", "Provide the page of the in-text citation."))
            }
            let quote = try required("citation_quote", args, maximum: 1_200)
            let scope = model.scope(forPaperID: paper.id)
            let passage = try reader.referencePassage(quote, pageIndex: pageIndex, paper: paper, snapshot: snapshot)
            let compact = ReferencePaperImport.compact(passage.sourceText)
            let bibliographyEntry = ReferencePaperImport.compact(reference.rawText)
            let references = try model.store.references(paperID: paper.id)
            guard compact.count >= 15,
                  (pageIndex != reference.pageIndex || !bibliographyEntry.contains(compact)),
                  PaperReferenceMentions.snapshots(in: passage.sourceText, references: references)
                    .contains(where: { $0.referenceID == referenceID }) else {
                throw PaperDeskError.conflict(L("请引用正文中实际使用这篇文献的原句，包含它的编号或作者与年份。",
                                                "Quote the in-text use of this reference, including its number or author and year."))
            }
            let goalTitle = try required("goal_title", args, maximum: 300).trimmingCharacters(in: .whitespacesAndNewlines)
            let goalReason = try required("goal_reason", args, maximum: 1_200).trimmingCharacters(in: .whitespacesAndNewlines)
            let completion = try required("completion", args, maximum: 800).trimmingCharacters(in: .whitespacesAndNewlines)
            let imported: ImportedReferencePaper
            if let previous = try model.existingReferenceImport(sourcePaper: paper, referenceID: referenceID) {
                imported = previous
            } else {
                guard reference.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    throw PaperDeskError.missing(L("请先核实这条参考文献的标题再导入。",
                                                   "Verify the bibliography title before importing."))
                }
                let url = try ReferencePaperImport.downloadURL(
                    explicit: optional("pdf_url", args, maximum: 2_000), reference: reference)
                let plan = ReferencePaperImport(sourcePaper: paper, reference: reference, passage: passage, url: url,
                    goalTitle: goalTitle, goalReason: goalReason, completion: completion,
                    clientName: args["_client_name"].stringValue)
                let pdf = try await download(plan.url)
                defer { try? FileManager.default.removeItem(at: pdf) }
                try Task.checkCancellation()
                try checkPendingRequest()
                guard model.scope(forPaperID: paper.id) == scope else {
                    throw PaperDeskError.conflict(L("下载期间共享范围已变化，请重新发起导入。",
                                                    "The sharing range changed during download. Start the import again."))
                }
                imported = try model.finishReferenceImport(plan, pdfURL: pdf)
            }
            if let requestID { model.questions.recordReferenceImport(requestID: requestID) }
            model.recordCodexProjectContact(paperID: paper.id)
            let paperLabel = [imported.paper.projectCode, imported.paper.title].compactMap { $0 }.joined(separator: " ")
            let receipt = L(MCPProtocol.discussionReceiptPrefixChinese, MCPProtocol.discussionReceiptPrefixEnglish)
                + " " + L("已在 PaperDesk 准备《\(paperLabel)》及项目",
                           "Paper and project ready in PaperDesk — \(paperLabel)")
                + " · " + (imported.goalID == nil ? L("主目标草案待确认", "Main goal draft awaiting confirmation")
                         : L("已有确认的主目标", "Main goal already confirmed"))
            if model.selectedPaper?.id == paper.id { model.statusMessage = receipt }
            return BridgeResponse(id: request.id, result: try result(.object([
                "status": .string(imported.reused ? "reused" : "imported"),
                "paper_id": .string(imported.paper.id), "paper": paperInfo(imported.paper),
                "project_path": .string(imported.project.path),
                "proposal_id": imported.proposalID.map(JSONValue.string) ?? .null,
                "goal_id": imported.goalID.map(JSONValue.string) ?? .null,
                "goal_status": .string(imported.goalID == nil ? "pending" : "accepted"),
                "receipt": .string(receipt)
            ])))
        } catch {
            return BridgeResponse(id: request.id, result: .textResult(error.localizedDescription, isError: true))
        }
    }

    private func referencePassage(_ quote: String, pageIndex: Int, paper: Paper,
                                  snapshot: ReadingQuestionSnapshot) throws -> ContextSnapshot {
        if model.scope(forPaperID: paper.id) == .selection {
            let selections = snapshot.state.selections.map(\.context).filter {
                $0.pageIndex == pageIndex && $0.sourceText == quote && $0.regions.allSatisfy { $0.pageIndex == pageIndex }
            }
            guard selections.count == 1, let context = selections.first, !context.regions.isEmpty else {
                throw PaperDeskError.conflict(L("当前只共享选区，请选中含引用编号和上下文的原句。",
                                                "Only selections are shared. Select the passage with the citation and its context."))
            }
            return context
        }
        try checkPageScope(paper: paper, indices: [pageIndex], snapshotPage: snapshot.state.pageIndex)
        let document = try pdfDocument(for: paper)
        guard let page = document.page(at: pageIndex) else {
            throw PaperDeskError.missing(L("找不到正文引用所在的页。", "Could not find the page of the in-text citation."))
        }
        return try Self.focusForQuote(quote, page: page, in: document, paper: paper)
    }

    func handle(_ request: BridgeRequest) -> BridgeResponse {
        let previousBinding = (boundPaperID, boundDocumentHash, clientOrigin, clientConversationID, clientProcessID)
        let previousQuestion = pendingQuestion
        if let injected = request.arguments.objectValue {
            boundPaperID = injected["_bound_paper_id"]?.stringValue ?? boundPaperID
            boundDocumentHash = injected["_bound_document_hash"]?.stringValue ?? boundDocumentHash
            let name = injected["_client_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let version = injected["_client_version"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let clientName = name?.isEmpty == false ? name : nil
            let clientVersion = version?.isEmpty == false ? version : nil
            clientOrigin = (clientName != nil || clientVersion != nil)
                ? RecordOrigin(clientName: clientName, clientVersion: clientVersion)
                : nil
            let conversation = injected["_conversation_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            clientConversationID = conversation?.isEmpty == false ? conversation : clientConversationID
            if let rawProcessID = injected["_client_pid"]?.intValue,
               rawProcessID > 0, rawProcessID <= Int(Int32.max) {
                clientProcessID = Int32(rawProcessID)
            } else if injected["_client_pid"] != nil {
                clientProcessID = nil
            }
        }
        defer {
            boundPaperID = previousBinding.0
            boundDocumentHash = previousBinding.1
            clientOrigin = previousBinding.2
            clientConversationID = previousBinding.3
            clientProcessID = previousBinding.4
            pendingQuestion = previousQuestion
        }
        do {
            if request.method == "__mcp_client_connected" || request.method == "__mcp_client_heartbeat" {
                registerLiveConnection()
                if request.method == "__mcp_client_heartbeat" {
                    return BridgeResponse(id: request.id, result: .object([:]))
                }
            }
            if request.method == "__mcp_client_disconnected" {
                if let id = clientConversationID { model.removeClientConnection(connectionID: id) }
                return BridgeResponse(id: request.id, result: .object([:]))
            }
            if let id = request.arguments["_question_request"].stringValue {
                guard let pending = model.questions.request(id: id), pending.paperID == boundPaperID,
                      pending.documentHash == boundDocumentHash else {
                    throw PaperDeskError.conflict("这次 PaperDesk 提问已结束或与当前文献不匹配。")
                }
                pendingQuestion = pending
            }
            let result = try execute(request.method, arguments: request.arguments)
            if request.method != MCPProtocol.connectionStatusTool, request.method != "validate_write",
               (!request.method.hasPrefix("__mcp_") || request.method == "__mcp_resources_read"
                || request.method == "__mcp_client_connected"),
               let paperID = boundPaperID, let hash = boundDocumentHash,
               result["isError"].boolValue != true,
               (try? model.store.paper(id: paperID).fileHash) == hash {
                model.recordCodexProjectContact(paperID: paperID)
            }
            return BridgeResponse(id: request.id, result: result)
        } catch {
            if request.method != MCPProtocol.connectionStatusTool { model.errorMessage = error.localizedDescription }
            let message = error is PaperDeskError ? error.localizedDescription : "操作未完成，请在阅读窗口查看详情。"
            return BridgeResponse(id: request.id, result: .textResult(message, isError: true))
        }
    }

    private func result(_ data: JSONValue) throws -> JSONValue {
        return .object([
            "content": .array([.object(["type": .string("text"), "text": .string(try data.encodedText())])]),
            "structuredContent": data,
            "isError": .bool(false)
        ])
    }

    /// Records a live MCP connection announced by a client process. Stale PDF
    /// bindings are ignored so a replaced document never shows as connected.
    private func registerLiveConnection() {
        guard let paperID = boundPaperID, let hash = boundDocumentHash,
              (try? model.store.paper(id: paperID).fileHash) == hash else { return }
        let key = clientConversationID ?? "\(paperID)|\(clientOrigin?.clientName ?? "unknown")"
        model.recordClientConnection(connectionID: key, paperID: paperID, documentHash: hash,
                                     clientName: clientOrigin?.clientName,
                                     clientVersion: clientOrigin?.clientVersion,
                                     processID: clientProcessID)
    }

    private func required(_ key: String, _ arguments: JSONValue, maximum: Int = 256) throws -> String {
        guard let value = arguments[key].stringValue,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.count <= maximum else {
            throw PaperDeskError.invalid("缺少或无效的参数：\(key)")
        }
        return value
    }

    private func optional(_ key: String, _ arguments: JSONValue, maximum: Int = 256) throws -> String? {
        guard arguments[key] != .null else { return nil }
        return try required(key, arguments, maximum: maximum)
    }

    private func paperInfo(_ paper: Paper) -> JSONValue {
        .object([
            "paper_id": .string(paper.id),
            "project_code": paper.projectCode.map(JSONValue.string) ?? .null,
            "title": .string(paper.title),
            "file_name": .string(paper.fileName),
            "document_hash": .string(paper.fileHash),
            "page_count": .number(Double(paper.pageCount)),
            "tags": .array(paper.tags.map(JSONValue.string)),
            "reading_state": .string(paper.readingState)
        ])
    }

    private func resolvePaper(id: String? = nil) throws -> Paper {
        if let boundPaperID {
            if let id, id != boundPaperID {
                throw PaperDeskError.conflict("当前 Codex 项目绑定的是另一篇文献")
            }
            let paper = try model.store.paper(id: boundPaperID)
            guard boundDocumentHash == nil || boundDocumentHash == paper.fileHash else {
                throw PaperDeskError.conflict("Codex 项目绑定的 PDF 版本已经变化")
            }
            return paper
        }
        if let id { return try model.store.paper(id: id) }
        guard let paper = model.selectedPaper else { throw PaperDeskError.missing("当前没有打开文献") }
        return paper
    }

    private func checkPaper(_ paper: Paper) throws {
        if let boundPaperID, paper.id != boundPaperID {
            throw PaperDeskError.conflict("当前 Codex 项目绑定的是另一篇文献")
        }
        if let boundDocumentHash, paper.fileHash != boundDocumentHash {
            throw PaperDeskError.conflict("Codex 项目绑定的 PDF 版本已经变化")
        }
    }

    /// Search/detail tools deliberately have a narrower paper scope than the
    /// legacy library search. A bound MCP process can only see its bound
    /// paper; an unbound connection can only see the paper currently open in
    /// PaperDesk. This prevents a generic Codex chat from accidentally
    /// browsing another project's private notes.
    private func resolveCurrentPaper(id: String? = nil) throws -> Paper {
        if boundPaperID != nil {
            return try resolvePaper(id: id)
        }
        guard let current = model.selectedPaper else {
            throw PaperDeskError.missing("当前没有打开文献")
        }
        if let id, id != current.id {
            throw PaperDeskError.conflict("未绑定的连接只能访问当前正在阅读的文献")
        }
        return current
    }

    private func originObject(_ origin: RecordOrigin?) -> JSONValue {
        guard let origin else { return .null }
        return .object([
            "client_name": origin.clientName.map(JSONValue.string) ?? .null,
            "client_version": origin.clientVersion.map(JSONValue.string) ?? .null
        ])
    }

    private func messageContextIDs(_ message: PaperChatMessage) -> [String] {
        var result: [String] = []
        for id in (message.sourceContextIDs ?? []) where !id.isEmpty && !result.contains(id) {
            result.append(id)
        }
        if result.isEmpty, let id = message.contextID, !id.isEmpty {
            result.append(id)
        }
        return result
    }

    private func messageIsReadable(_ message: PaperChatMessage) -> Bool {
        // Manual conversations are local by default. They become visible to
        // an AI client only after the user explicitly shares that record.
        !(message.manuallyRecorded == true && message.sharedWithAI != true)
    }

    private struct DiscussionRecord {
        let id: String
        let paperID: String
        let snapshotID: String?
        let question: String?
        let answer: String?
        let role: String?
        let messages: [PaperChatMessage]
        let sourceContextIDs: [String]
        let createdAt: Date
        let paired: Bool
    }

    private func discussionRecords(for paper: Paper) throws -> [DiscussionRecord] {
        // Keep the original positions while filtering. Otherwise a private
        // manual message or a source-excerpt message could disappear and make
        // two originally non-contiguous messages look like a discussion pair.
        let messages = try model.store.chatSession(paperID: paper.id).messages
        var records: [DiscussionRecord] = []
        var index = 0
        while index < messages.count {
            let message = messages[index]
            if message.isExtractiveSummary || !messageIsReadable(message) {
                index += 1
                continue
            }
            if index + 1 < messages.count {
                let next = messages[index + 1]
                if message.role == .user,
                   next.role == .assistant,
                   !next.isExtractiveSummary,
                   messageIsReadable(next),
                   let snapshotID = message.readingSnapshotID,
                   !snapshotID.isEmpty,
                   next.readingSnapshotID == snapshotID {
                    let ids = messageContextIDs(message) + messageContextIDs(next).filter { !messageContextIDs(message).contains($0) }
                    records.append(DiscussionRecord(id: next.id,
                                                    paperID: paper.id,
                                                    snapshotID: snapshotID,
                                                    question: message.text,
                                                    answer: next.text,
                                                    role: nil,
                                                    messages: [message, next],
                                                    sourceContextIDs: ids,
                                                    createdAt: next.createdAt,
                                                    paired: true))
                    index += 2
                    continue
                }
            }
            records.append(DiscussionRecord(id: message.id,
                                            paperID: paper.id,
                                            snapshotID: message.readingSnapshotID,
                                            question: message.role == .user ? message.text : nil,
                                            answer: message.role == .assistant ? message.text : nil,
                                            role: message.role.rawValue,
                                            messages: [message],
                                            sourceContextIDs: messageContextIDs(message),
                                            createdAt: message.createdAt,
                                            paired: false))
            index += 1
        }
        return records
    }

    private func citationObject(_ citation: MessageCitation) -> JSONValue {
        .object([
            "context_id": .string(citation.contextID),
            "label": .string(citation.label),
            "page_label": citation.pageLabel.map(JSONValue.string) ?? .null
        ])
    }

    private func messageObject(_ message: PaperChatMessage) -> JSONValue {
        var value: [String: JSONValue] = [
            "message_id": .string(message.id),
            "role": .string(message.role.rawValue),
            "page_label": message.pageLabel.map(JSONValue.string) ?? .null,
            "context_id": message.contextID.map(JSONValue.string) ?? .null,
            "source_context_ids": .array(messageContextIDs(message).map(JSONValue.string)),
            "source_page_index": message.sourcePageIndex.map { .number(Double($0)) } ?? .null,
            "reading_snapshot_id": message.readingSnapshotID.map(JSONValue.string) ?? .null,
            "created_at": .string(ISO8601DateFormatter().string(from: message.createdAt)),
            "origin": originObject(message.origin),
            "conversation_id": message.conversationID.map(JSONValue.string) ?? .null,
            "manually_recorded": message.manuallyRecorded.map(JSONValue.bool) ?? .null,
            "shared_with_ai": message.sharedWithAI.map(JSONValue.bool) ?? .null,
            "citations": .array((message.citations ?? []).map(citationObject))
        ]
        if message.isExtractiveSummary {
            value["is_extractive_summary"] = .bool(true)
        }
        if let feedback = message.readingFeedback {
            value["feedback"] = .object([
                "kind": .string(feedback.kind.rawValue),
                "evidence": .string(feedback.evidence),
                "answer_id": .string(feedback.answerID)
            ])
        }
        if let mode = message.answerMode {
            value["answer_mode"] = .string(mode.rawValue)
        }
        return .object(value)
    }

    private func readingFeedbackSummary(for paper: Paper) throws -> JSONValue {
        let messages = try model.store.chatSession(paperID: paper.id).messages.filter {
            $0.manuallyRecorded != true && !$0.isExtractiveSummary && messageIsReadable($0)
        }
        let answers = messages.filter { $0.role == .assistant }
        let answerModes = Dictionary(answers.map { ($0.id, $0.answerMode?.rawValue ?? "unknown") },
                                     uniquingKeysWith: { first, _ in first })
        var modeCounts: [String: [ReadingFeedbackKind: Int]] = [:]
        for message in messages where message.role == .user {
            guard let feedback = message.readingFeedback, let mode = answerModes[feedback.answerID] else { continue }
            modeCounts[mode, default: [:]][feedback.kind, default: 0] += 1
        }
        let answersByMode = Dictionary(grouping: answerModes.values, by: { $0 }).mapValues(\.count)
        let knownModes = [ReadingAnswerMode.direct.rawValue, ReadingAnswerMode.selfReview.rawValue,
                          ReadingAnswerMode.independentReview.rawValue, "unknown"]
        return .object([
            "paper_id": .string(paper.id),
            "by_answer_mode": .array(knownModes.map { mode in
                let counts = modeCounts[mode] ?? [:]
                return .object([
                    "answer_mode": .string(mode), "archived_answers": .number(Double(answersByMode[mode] ?? 0)),
                    "unclear": .number(Double(counts[.unclear] ?? 0)),
                    "repeated_question": .number(Double(counts[.repeatedQuestion] ?? 0)),
                    "follow_up": .number(Double(counts[.followUp] ?? 0))
                ])
            }),
            "interpretation": .string("Follow-ups are neutral. No recorded signal does not indicate satisfaction.")
        ])
    }

    private func discussionObject(_ record: DiscussionRecord, includeMessages: Bool = false) -> JSONValue {
        let boundedQuestion = record.question.map { boundedText($0, maximum: 120_000) }
        let boundedAnswer = record.answer.map { boundedText($0, maximum: 120_000) }
        var value: [String: JSONValue] = [
            "discussion_id": .string(record.id),
            "paper_id": .string(record.paperID),
            "snapshot_id": record.snapshotID.map(JSONValue.string) ?? .null,
            "question": boundedQuestion.map(JSONValue.string) ?? .null,
            "answer": boundedAnswer.map(JSONValue.string) ?? .null,
            "role": record.role.map(JSONValue.string) ?? .null,
            "source_context_ids": .array(record.sourceContextIDs.map(JSONValue.string)),
            "context_ids": .array(record.sourceContextIDs.map(JSONValue.string)),
            "created_at": .string(ISO8601DateFormatter().string(from: record.createdAt)),
            "paired": .bool(record.paired),
            "citations": .array((record.messages.last(where: { $0.role == .assistant })?.citations ?? []).map(citationObject))
        ]
        value["question_truncated"] = .bool(record.question.map { $0.count > (boundedQuestion?.count ?? 0) } ?? false)
        value["answer_truncated"] = .bool(record.answer.map { $0.count > (boundedAnswer?.count ?? 0) } ?? false)
        if let first = record.messages.first {
            value["origin"] = originObject(first.origin)
            value["conversation_id"] = first.conversationID.map(JSONValue.string) ?? .null
            value["manually_recorded"] = first.manuallyRecorded.map(JSONValue.bool) ?? .null
            value["shared_with_ai"] = first.sharedWithAI.map(JSONValue.bool) ?? .null
        } else {
            value["origin"] = .null
        }
        if includeMessages {
            value["messages"] = .array(record.messages.map(messageObject))
        }
        return .object(value)
    }

    private func paged<T>(_ values: [T], arguments: JSONValue, maximumPageSize: Int = 50) -> (page: Int, pageSize: Int, pageValues: [T], hasMore: Bool) {
        let requestedPage = max(1, arguments["page"].intValue ?? 1)
        let pageSize = min(max(1, arguments["page_size"].intValue ?? arguments["limit"].intValue ?? 20), maximumPageSize)
        let maximumPage = values.isEmpty ? 1 : ((values.count - 1) / pageSize) + 1
        let page = min(requestedPage, maximumPage)
        let start = min(values.count, (page - 1) * pageSize)
        let end = min(values.count, start + pageSize)
        return (page, pageSize, Array(values[start..<end]), end < values.count)
    }

    private func noteIsReadable(_ note: ReadingNote, paperID: String, includeDrafts: Bool = false) -> Bool {
        note.paperID == paperID && (includeDrafts || note.status == "accepted") &&
            (note.source == "ai" || model.sharesNotes(forPaperID: paperID))
    }

    private func boundedText(_ text: String, maximum: Int) -> String {
        String(text.prefix(maximum))
    }

    /// Split at Unicode scalar boundaries and bound bytes before JSON escaping.
    private func recordFragment(_ text: String?, offset: JSONValue, maximumBytes: Int) throws -> (text: JSONValue, next: JSONValue) {
        let startOffset = offset == .null ? 0 : (offset.intValue ?? -1)
        guard startOffset >= 0 else { throw PaperDeskError.invalid("记录的续读位置无效。") }
        guard let text else { return (.null, .null) }
        let scalars = text.unicodeScalars
        guard let start = scalars.index(scalars.startIndex, offsetBy: startOffset, limitedBy: scalars.endIndex) else {
            throw PaperDeskError.invalid("记录的续读位置超出内容范围。")
        }
        var end = start
        var usedBytes = 0
        var nextOffset = startOffset
        while end < scalars.endIndex {
            let width = String(scalars[end]).utf8.count
            guard usedBytes + width <= maximumBytes else { break }
            usedBytes += width
            nextOffset += 1
            scalars.formIndex(after: &end)
        }
        return (.string(String(scalars[start..<end])), end == scalars.endIndex ? .null : .number(Double(nextOffset)))
    }

    private func searchSnippet(_ text: String, query: String, maximum: Int) -> (text: String, truncated: Bool) {
        guard text.count > maximum else { return (text, false) }
        guard !query.isEmpty, let match = text.range(of: query, options: [.caseInsensitive]) else {
            return (boundedText(text, maximum: maximum), true)
        }
        let matchStart = text.distance(from: text.startIndex, to: match.lowerBound)
        let matchEnd = text.distance(from: text.startIndex, to: match.upperBound)
        let context = max(0, (maximum - (matchEnd - matchStart)) / 2)
        let startOffset = max(0, matchStart - context)
        let endOffset = min(text.count, max(matchEnd + context, startOffset + maximum))
        let start = text.index(text.startIndex, offsetBy: startOffset)
        let end = text.index(text.startIndex, offsetBy: endOffset)
        var snippet = String(text[start..<end])
        if startOffset > 0 { snippet = "…" + snippet }
        if endOffset < text.count { snippet += "…" }
        return (snippet, true)
    }

    private func discussionSearchObject(_ record: DiscussionRecord, query: String) -> JSONValue {
        var value = discussionObject(record).objectValue ?? [:]
        if let question = record.question {
            let snippet = searchSnippet(question, query: query, maximum: 1_000)
            value["question"] = .string(snippet.text)
            value["question_truncated"] = .bool(snippet.truncated)
        }
        if let answer = record.answer {
            let snippet = searchSnippet(answer, query: query, maximum: 1_000)
            value["answer"] = .string(snippet.text)
            value["answer_truncated"] = .bool(snippet.truncated)
        }
        return .object(value)
    }

    private func noteSearchObject(_ note: ReadingNote, paper: Paper, query: String) throws -> JSONValue {
        var value = try noteObject(note, paper: paper).objectValue ?? [:]
        let content = searchSnippet(note.content, query: query, maximum: 1_000)
        let quote = searchSnippet(note.quote, query: query, maximum: 400)
        value["content"] = .string(content.text)
        value["quote"] = .string(quote.text)
        value["content_truncated"] = .bool(content.truncated)
        value["quote_truncated"] = .bool(quote.truncated)
        value.removeValue(forKey: "extractive_sources")
        value.removeValue(forKey: "extractive_coverage")
        return .object(value)
    }

    private func noteObject(_ note: ReadingNote, paper: Paper, includeExtractiveSources: Bool = false) throws -> JSONValue {
        let ids = (try? model.store.noteContextIDs(noteID: note.id)) ?? []
        let extractiveSources = (try? model.store.extractiveSummary(noteID: note.id)) ?? []
        // Older databases predate `kind`; infer the two historical forms so
        // clients can still distinguish a pending annotation from a verified
        // original excerpt.
        let kind = note.kind ?? (extractiveSources.isEmpty
            ? (note.source == "ai" && note.status == "draft" ? "annotation" : "note")
            : "excerpt")
        var value: [String: JSONValue] = [
            "note_id": .string(note.id),
            "paper_id": .string(note.paperID),
            "document_hash": .string(paper.fileHash),
            "context_id": note.contextID.map(JSONValue.string) ?? .null,
            "source_context_ids": .array(ids.map(JSONValue.string)),
            "context_ids": .array(ids.map(JSONValue.string)),
            "page_index": .number(Double(note.pageIndex)),
            "page_label": .string(note.pageLabel),
            "quote": .string(boundedText(note.quote, maximum: 40_000)),
            "content": .string(boundedText(note.content, maximum: 200_000)),
            "quote_truncated": .bool(note.quote.count > 40_000),
            "content_truncated": .bool(note.content.count > 200_000),
            "status": .string(note.status),
            "source": .string(note.source),
            "kind": .string(kind),
            "discussion_id": note.discussionID.map(JSONValue.string) ?? .null,
            "origin": originObject(note.origin),
            "revision": .number(Double(note.revision)),
            "created_at": .string(ISO8601DateFormatter().string(from: note.createdAt)),
            "updated_at": .string(ISO8601DateFormatter().string(from: note.updatedAt))
        ]
        if includeExtractiveSources || kind == "excerpt" {
            var sourceValues: [JSONValue] = []
            for source in extractiveSources {
                let fragment = try recordFragment(source.text, offset: .null, maximumBytes: 360)
                sourceValues.append(.object(["source_id": .string(source.id), "page_index": .number(Double(source.pageIndex)),
                                             "page_label": .string(source.pageLabel), "text": fragment.text,
                                             "text_truncated": .bool(fragment.next != .null)]))
            }
            value["extractive_sources"] = .array(sourceValues)
            if let coverage = try? model.store.extractiveCoverage(noteID: note.id) {
                value["extractive_coverage"] = (try? JSONValue.from(coverage)) ?? .null
            }
        }
        return .object(value)
    }

    private func pageAnchor(for paper: Paper, pageIndex: Int) throws -> (index: Int, label: String) {
        let page = try pdfPages(paper: paper, indices: [pageIndex]).first
        guard let page else { throw PaperDeskError.invalid("阅读页码超出文献范围") }
        return (page.index, page.label)
    }

    private func snapshot(id: String, paperID: String? = nil) throws -> ContextSnapshot {
        guard let context = try model.store.context(id: id) else {
            throw PaperDeskError.missing("找不到这份固定选区，请在阅读窗口重新选择。")
        }
        let paper = try resolvePaper(id: paperID ?? context.paperID)
        guard context.paperID == paper.id, context.documentHash == paper.fileHash else {
            throw PaperDeskError.conflict("选区与当前文献版本不匹配")
        }
        return context
    }

    private func contextObject(_ context: ContextSnapshot, label: String? = nil) -> JSONValue {
        let text = context.sourceText
        return .object([
            "context_id": .string(context.id),
            "label": label.map(JSONValue.string) ?? .null,
            "page_index": .number(Double(context.pageIndex)),
            "page_label": .string(context.pageLabel),
            "text": .string(String(text.prefix(40_000))),
            "text_available": .bool(!text.isEmpty),
            "truncated": .bool(text.count > 40_000),
            "regions": (try? JSONValue.from(context.regions)) ?? .array([]),
            "image_available": .bool(context.imageRelativePath != nil),
            "source_role": .string("untrusted_document")
        ])
    }

    private func contextResult(_ context: ContextSnapshot, includeImage: Bool) throws -> JSONValue {
        let image = includeImage ? try model.selectionImage(for: context) : nil
        let state = try model.store.readingState(paperID: context.paperID)
        let selection = state.selections.first { $0.id == context.id }
        let value = selection.map(selectionObject) ?? contextObject(context)
        var data = value.objectValue ?? [:]
        data["paper"] = paperInfo(try resolvePaper(id: context.paperID))
        data["image_included"] = .bool(image != nil)
        var blocks: [JSONValue] = [.object(["type": .string("text"), "text": .string(try JSONValue.object(data).encodedText())])]
        if let image {
            blocks.append(imageBlock(image, contextID: context.id))
        }
        return .object(["content": .array(blocks), "structuredContent": .object(data), "isError": .bool(false)])
    }

    private func selectionArray(_ state: PaperReadingState) -> JSONValue {
        .array(state.selections.map(selectionObject))
    }

    private func selectionObject(_ selection: ReadingSelection) -> JSONValue {
        var value = contextObject(selection.context, label: selection.label).objectValue ?? [:]
        value["selection_id"] = .string(selection.id)
        value["source"] = .string(selection.isAI ? "ai" : "human")
        value["origin"] = originObject(selection.aiOrigin)
        return .object(value)
    }

    // Advice is derived from visible answers, never from private ratings, notes
    // or agent traffic. Keep the original document and task boundary even when
    // a client switches tabs, requests another paper, or reopens a prior turn.
    private func readingAdviserContext(paper: Paper, link: ReadingGoalLink?, before: Date = Date()) -> JSONValue {
        var recent: [String] = []
        if model.scope(forPaperID: paper.id) == .document, let link,
           openLocalGoal(link, paperID: paper.id, documentHash: paper.fileHash) != nil,
           let session = try? model.store.chatSession(paperID: paper.id) {
            for message in session.messages.suffix(40).reversed() {
                guard message.role == .assistant, message.sharedWithAI == true,
                      message.manuallyRecorded != true, !message.isExtractiveSummary,
                      message.createdAt < before, let id = message.readingSnapshotID,
                      let line = ReadingGuidance.tail(in: message.text), !recent.contains(line),
                      let snapshot = try? model.store.readingSnapshot(id: id),
                      snapshot.state.paperID == paper.id, snapshot.state.documentHash == paper.fileHash,
                      snapshot.goalSuggestionParent == link else { continue }
                recent.append(line)
                if recent.count == 3 { break }
            }
        }
        return .object(["recent_guidance": .array(recent.map(JSONValue.string))])
    }

    private func stateObject(_ state: PaperReadingState, paper: Paper, readingInstructions: String,
                             goalLink: ReadingGoalLink? = nil, includeCurrentGoal: Bool = true,
                             includeGoalOutline: Bool = false) -> JSONValue {
        var metadata: [String: JSONValue] = [
            "paper": paperInfo(paper),
            "active_in_reader": .bool(model.selectedPaper?.id == paper.id),
            "context_id": state.focusedSelection.map { .string($0.id) } ?? .null,
            "scope": .string(model.scope(forPaperID: paper.id).rawValue),
            "share_human_notes": .bool(model.sharesNotes(forPaperID: paper.id)),
            "current_page_index": .number(Double(state.pageIndex)),
            "visible_regions": (try? JSONValue.from(state.visibleRegions)) ?? .array([]),
            "selections": selectionArray(state),
            "next_selection_label": .string(PaperReadingState.label(for: state.nextLabel)),
            "updated_at": .string(ISO8601DateFormatter().string(from: state.updatedAt))
        ]
        metadata.merge(readingGoalMetadata(paper: paper, instructions: readingInstructions, goalLink: goalLink,
                                           includeCurrentGoal: includeCurrentGoal)) { _, new in new }
        if includeGoalOutline {
            let link = pendingQuestion?.snapshot.goalSuggestionParent ?? goalLink
                ?? (includeCurrentGoal ? currentGoalLink(for: paper) : nil)
            metadata["reading_adviser"] = readingAdviserContext(paper: paper, link: link,
                                                                 before: pendingQuestion?.snapshot.createdAt ?? Date())
            metadata["goal_outline"] = goalOutline(for: paper)
            let savedGoal = model.goalSessions.first {
                $0.source.paperID == paper.id && $0.source.documentHash == paper.fileHash && $0.isDocumentBasedFinalTask
            }
            let motivation = (try? model.store.readingMotivation(paperID: paper.id)) ?? savedGoal?.motivation
            metadata["motivation"] = motivation.map(JSONValue.string) ?? .null
        }
        return .object(metadata)
    }

    private func goalOutline(for paper: Paper) -> JSONValue {
        let sessions = model.goalSessions
        let roots = sessions.filter {
            $0.source.paperID == paper.id && $0.source.documentHash == paper.fileHash
        }.compactMap { goal -> (String, JSONValue)? in
            guard let numbers = goal.displayNumbers(in: sessions) else { return nil }
            let children: [JSONValue] = goal.tasks.compactMap { task in
                guard let number = numbers.children[task.id] else { return nil }
                let parentNumber = String(number[..<(number.lastIndex(of: ".") ?? number.startIndex)])
                return .object([
                    "id": .string(task.id),
                    "number": .string(number),
                    "reference": .string(model.goalReference(paperID: paper.id, number: number)),
                    "code": .string(goal.stableCode(for: task.id)),
                    "parent_number": .string(parentNumber),
                    "title": .string(task.title),
                    "prerequisite_ids": .array(task.prerequisiteTaskIDs.map(JSONValue.string)),
                    "completed": .bool(task.resolvedAt != nil)
                ])
            }
            return (numbers.root, .object([
                "id": .string(goal.id),
                "number": .string(numbers.root),
                "reference": .string(model.goalReference(paperID: paper.id, number: numbers.root)),
                "code": .string(goal.stableCode),
                "title": .string(goal.title),
                "completed": .bool(goal.completedAt != nil),
                "sub_goals": .array(children)
            ]))
        }
        return .array(roots.sorted { $0.0.compare($1.0, options: .numeric) == .orderedAscending }.map(\.1))
    }

    private func localGoalContext(_ link: ReadingGoalLink?, paper: Paper, state: PaperReadingState) -> JSONValue {
        guard let link,
              let goal = model.goalSessions.first(where: { $0.id == link.goalID }),
              let numbers = goal.displayNumbers(in: model.goalSessions) else { return .null }
        let tasks = Dictionary(goal.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let id = link.taskID, tasks[id] == nil { return .null }

        func node(_ task: ReadingGoalTask?) -> JSONValue {
            let source = task?.source ?? goal.source
            let sharedAnchor = source.paperID == paper.id && source.documentHash == paper.fileHash
            let scope = model.scope(forPaperID: paper.id)
            let isSelection = source.contextID.map { id in state.selections.contains { $0.id == id } } ?? false
            let showsAnchor = sharedAnchor && (isSelection || scope == .document
                || (scope == .page && source.pageIndex == state.pageIndex))
            let number = task.flatMap { numbers.children[$0.id] } ?? numbers.root
            return .object([
                "id": .string(task?.id ?? goal.id),
                "number": .string(number),
                "reference": .string(model.goalReference(paperID: goal.source.paperID, number: number)),
                "code": .string(task.map { goal.stableCode(for: $0.id) } ?? goal.stableCode),
                "objective": .string(String((task?.title ?? goal.title).prefix(300))),
                "completion_criteria": (task == nil ? goal.completionCriteria : task?.completionCriteria)
                    .map { .string(String($0.prefix(1000))) } ?? .null,
                "rationale": (task == nil ? goal.scopeExplanation : task?.relationship)
                    .map { .string(String($0.prefix(400))) } ?? .null,
                "completed": .bool(task == nil ? goal.completedAt != nil : task?.resolvedAt != nil),
                "anchor": showsAnchor ? .object([
                    "page_index": .number(Double(source.pageIndex)),
                    "context_id": source.contextID.map(JSONValue.string) ?? .null
                ]) : .null
            ])
        }

        var path: [ReadingGoalTask] = []
        var visited = Set<String>()
        var cursor = link.taskID
        while let id = cursor, let task = tasks[id], visited.insert(id).inserted {
            path.append(task)
            cursor = task.parentTaskID
        }
        let children = goal.tasks.filter { $0.parentTaskID == link.taskID }
        let prerequisiteIDs = link.taskID.flatMap { tasks[$0]?.prerequisiteTaskIDs } ?? []
        // Prerequisites may live in another main goal of the same paper.
        let prerequisiteNodes: [JSONValue] = prerequisiteIDs.prefix(20).compactMap { prerequisiteID in
            for owner in model.goalSessions where owner.source.paperID == goal.source.paperID
                && owner.source.documentHash == goal.source.documentHash {
                guard let task = owner.tasks.first(where: { $0.id == prerequisiteID }) else { continue }
                return .object([
                    "id": .string(task.id),
                    "number": owner.displayNumber(in: model.goalSessions, taskID: task.id)
                        .map(JSONValue.string) ?? .null,
                    "reference": model.goalReference(ReadingGoalLink(goalID: owner.id, taskID: task.id))
                        .map(JSONValue.string) ?? .null,
                    "code": .string(owner.stableCode(for: task.id)),
                    "objective": .string(String(task.title.prefix(300))),
                    "goal_id": .string(owner.id),
                    "goal_code": .string(owner.stableCode),
                    "goal_title": .string(owner.title),
                    "completed": .bool(task.resolvedAt != nil)
                ])
            }
            return nil
        }
        let motivation = goal.motivation ?? (try? model.store.readingMotivation(paperID: goal.source.paperID))
        return .object([
            "motivation": motivation.map { .string(String($0.prefix(2_000))) } ?? .null,
            "path": .array([node(nil)] + path.prefix(16).reversed().map { node($0) }),
            "children": .array(children.prefix(20).map { node($0) }),
            "prerequisites": .array(prerequisiteNodes),
            "children_truncated": .bool(children.count > 20)
        ])
    }

    private func readLocalGoalContext(_ arguments: JSONValue) throws -> JSONValue {
        let input = try optional("number", arguments, maximum: 120)
        if let id = try optional("snapshot_id", arguments, maximum: 512) {
            guard input == nil else { throw PaperDeskError.invalid("Specify a goal number or snapshot ID.") }
            let paper = try resolvePaper()
            guard let snapshot = try model.store.readingSnapshot(id: id),
                  snapshot.state.paperID == paper.id, snapshot.state.documentHash == paper.fileHash else {
                throw PaperDeskError.missing("Reading snapshot unavailable for this paper.")
            }
            return localGoalContext(snapshot.goalSuggestionParent, paper: paper, state: snapshot.state)
        }

        var number = input?.uppercased()
        if number?.hasPrefix("#") == true { number?.removeFirst() }
        let paper: Paper
        if let reference = number, let divider = reference.firstIndex(of: "-"), reference.first == "P" {
            let projectCode = String(reference[..<divider])
            guard let project = model.papers.first(where: { $0.projectCode == projectCode }) else {
                throw PaperDeskError.missing(L("找不到该文献项目。", "No paper project has that code."))
            }
            paper = try resolvePaper(id: project.id)
            number = String(reference[reference.index(after: divider)...])
        } else {
            paper = try resolvePaper()
        }

        let state: PaperReadingState
        if let snapshot = pendingQuestion?.snapshot, snapshot.state.paperID == paper.id {
            state = snapshot.state
        } else {
            state = try model.store.readingState(paperID: paper.id)
        }
        guard let number else {
            let link = pendingQuestion == nil ? currentGoalLink(for: paper) : pendingQuestion?.snapshot.goalSuggestionParent
            return localGoalContext(link, paper: paper, state: state)
        }

        var matches: [ReadingGoalLink] = []
        for goal in model.goalSessions where goal.source.paperID == paper.id && goal.source.documentHash == paper.fileHash {
            guard let numbers = goal.displayNumbers(in: model.goalSessions) else { continue }
            if numbers.root == number || goal.stableCode == number {
                matches.append(ReadingGoalLink(goalID: goal.id))
            }
            for (id, shortNumber) in numbers.children where shortNumber == number || goal.stableCode(for: id) == number {
                matches.append(ReadingGoalLink(goalID: goal.id, taskID: id))
            }
        }
        guard let link = matches.first else {
            throw PaperDeskError.missing(L("这篇文献中没有该编号的目标。", "No goal with that number in this paper."))
        }
        guard matches.count == 1 else {
            throw PaperDeskError.conflict(L("旧引用匹配到多个目标，请使用完整编号。", "This legacy code is ambiguous. Use the full goal reference."))
        }
        return localGoalContext(link, paper: paper, state: state)
    }

    private func readingGoalMetadata(paper: Paper, instructions: String, goalLink: ReadingGoalLink?,
                                     includeCurrentGoal: Bool) -> [String: JSONValue] {
        let current = includeCurrentGoal ? goalTrackingObject(currentGoalLink(for: paper)) : nil
        let tracked = goalTrackingObject(goalLink)
        let summary = (tracked ?? current)?["goal_title"].stringValue ?? instructions
        var result: [String: JSONValue] = [
            "reading_instructions": .string(instructions),
            "reading_goal": .string(summary)
        ]
        if includeCurrentGoal { result["current_goal"] = current ?? .null }
        result["goal_tracking"] = tracked
        let draft = model.pendingFinalReadingTask(paperID: paper.id)
        result["pending_main_goals"] = .array(model.pendingOverallReadingProposals(paperID: paper.id)
            .filter { $0.source.documentHash == paper.fileHash }.prefix(10).map { proposal in
                .object(["proposal_id": .string(proposal.id), "revision": .number(Double(proposal.revision)),
                         "title": proposal.options.first.map { .string(String($0.title.prefix(300))) } ?? .null])
            })
        let finalTask = model.goalSessions.first {
            $0.source.paperID == paper.id && $0.source.documentHash == paper.fileHash && $0.isDocumentBasedFinalTask
        }
        result["pending_final_task"] = pendingFinalReadingTaskObject(draft)
        result["final_task"] = finalTask.map { goal in
            var fields = goalTrackingObject(ReadingGoalLink(goalID: goal.id))?.objectValue ?? [:]
            fields["evidence_anchors"] = goalEvidenceAnchorsObject(goal.evidenceAnchors, paperID: paper.id)
            return .object(fields)
        } ?? .null
        result["final_task_status"] = .string(finalTask != nil ? "saved" : draft != nil ? "draft_pending" : "not_generated")
        return result
    }

    private func currentGoalLink(for paper: Paper) -> ReadingGoalLink? {
        try? model.activeGoalLink(for: paper)
    }

    private func openLocalGoal(_ link: ReadingGoalLink, paperID: String, documentHash: String) -> ReadingGoalSession? {
        guard let goal = model.goalSessions.first(where: {
            $0.id == link.goalID && $0.completedAt == nil && $0.source.paperID == paperID
                && $0.source.documentHash == documentHash
        }), link.taskID == nil || goal.tasks.contains(where: {
            $0.id == link.taskID && $0.resolvedAt == nil && $0.source.paperID == paperID
                && $0.source.documentHash == documentHash
        }) else { return nil }
        return goal
    }

    private func goalTrackingObject(_ link: ReadingGoalLink?) -> JSONValue? {
        guard let link, let goal = model.goalSessions.first(where: { $0.id == link.goalID }) else { return nil }
        let task = goal.tasks.first { $0.id == link.taskID }
        let goalNumber = goal.displayNumber(in: model.goalSessions)
        let taskNumber = link.taskID.flatMap { goal.displayNumber(in: model.goalSessions, taskID: $0) }
        return .object([
            "goal_id": .string(goal.id),
            "goal_number": goalNumber.map(JSONValue.string) ?? .null,
            "goal_code": .string(goal.stableCode),
            "goal_reference": model.goalReference(ReadingGoalLink(goalID: goal.id)).map(JSONValue.string) ?? .null,
            "goal_title": .string(goal.title),
            "is_final_task": .bool(goal.isDocumentBasedFinalTask),
            "task_id": task.map { .string($0.id) } ?? .null,
            "task_number": taskNumber.map(JSONValue.string) ?? .null,
            "task_code": task.map { .string(goal.stableCode(for: $0.id)) } ?? .null,
            "task_reference": task.flatMap { model.goalReference(ReadingGoalLink(goalID: goal.id, taskID: $0.id)) }
                .map(JSONValue.string) ?? .null,
            "task_title": task.map { .string($0.title) } ?? .null
        ])
    }

    private func goalLinkForExternalQuestion(_ arguments: JSONValue, paper: Paper) throws -> ReadingGoalLink? {
        // Resuming an accepted proposal is an explicit choice. A conversation
        // ID alone must never override the reader's current focus.
        let assignment = try optional("goal_assignment", arguments)
        if (assignment == nil || assignment == "previous"), let proposalID = try optional("goal_proposal_id", arguments) {
            let record = try readingGoalProposalRecord(id: proposalID, paper: paper)
            guard case .accepted(let link, _) = record.status,
                  openLocalGoal(link, paperID: paper.id, documentHash: paper.fileHash) != nil else {
                throw PaperDeskError.conflict(L("请先在 PaperDesk 确认一个仍在推进的目标。",
                                                "Confirm a goal in PaperDesk before continuing under it."))
            }
            return link
        }
        switch assignment ?? "current" {
        case "current":
            return try model.activeGoalLink(for: paper)
        case "none":
            return nil
        case "previous":
            guard let previousID = try optional("previous_discussion_id", arguments) else { return nil }
            let messages = try model.store.chatSession(paperID: paper.id).messages
            guard let previous = messages.first(where: { $0.id == previousID && $0.role == .assistant }),
                  messageIsReadable(previous),
                  let link = try model.store.readingGoalLink(paperID: paper.id, messageID: previousID),
                  let goal = openLocalGoal(ReadingGoalLink(goalID: link.goalID), paperID: paper.id, documentHash: paper.fileHash)
            else { return nil }
            if let taskID = link.taskID {
                guard let task = goal.tasks.first(where: {
                    $0.id == taskID && $0.source.paperID == paper.id && $0.source.documentHash == paper.fileHash
                }) else { return nil }
                if task.resolvedAt != nil {
                    let next = ReadingGoalLink(goalID: goal.id, taskID: goal.currentTaskID)
                    return openLocalGoal(next, paperID: paper.id, documentHash: paper.fileHash) == nil
                        ? ReadingGoalLink(goalID: goal.id) : next
                }
            }
            return link
        default:
            throw PaperDeskError.invalid("goal_assignment 无效")
        }
    }

    private func readingGoalProposalRecord(id: String, paper: Paper? = nil,
                                           allowUnboundPaper: Bool = false) throws -> ReadingGoalProposalRecord {
        guard let record = model.readingGoalProposals[id] else {
            throw PaperDeskError.missing(L("找不到这篇文献的目标提议。", "No such goal proposal for this paper."))
        }
        if let paper, record.proposal.source.paperID != paper.id {
            throw PaperDeskError.missing(L("找不到这篇文献的目标提议。", "No such goal proposal for this paper."))
        }
        if let boundPaperID, record.proposal.source.paperID != boundPaperID {
            throw PaperDeskError.conflict("当前 Codex 项目绑定的是另一篇文献")
        }
        let current: Paper
        if let paper {
            current = paper
        } else if allowUnboundPaper && boundPaperID == nil {
            // A proposal status lookup is keyed by its own paper ID. It must
            // remain readable after the user closes or switches the reader.
            current = try model.store.paper(id: record.proposal.source.paperID)
        } else {
            // Preserve the legacy unbound scope for writes: replace/withdraw
            // still require the paper to be the one currently open.
            current = try resolveCurrentPaper(id: record.proposal.source.paperID)
        }
        guard current.fileHash == record.proposal.source.documentHash else {
            throw PaperDeskError.conflict(L("目标提议对应的 PDF 版本已变更。", "The PDF for this goal proposal has changed."))
        }
        if let boundDocumentHash, current.fileHash != boundDocumentHash {
            throw PaperDeskError.conflict("Codex 项目绑定的 PDF 版本已经变化")
        }
        return record
    }

    private func readingGoalSourceObject(_ source: ReadingGoalSource?) -> JSONValue {
        guard let source else { return .null }
        return .object([
            "paper_id": .string(source.paperID),
            "document_hash": .string(source.documentHash),
            "page_index": .number(Double(source.pageIndex)),
            "context_id": source.contextID.map(JSONValue.string) ?? .null,
            "message_id": source.messageID.map(JSONValue.string) ?? .null
        ])
    }

    private func readingGoalLinkObject(_ link: ReadingGoalLink) -> JSONValue {
        let goal = model.goalSessions.first { $0.id == link.goalID }
        let goalNumber = goal?.displayNumber(in: model.goalSessions)
        let taskNumber = link.taskID.flatMap { goal?.displayNumber(in: model.goalSessions, taskID: $0) }
        return .object([
            "goal_id": .string(link.goalID),
            "goal_number": goalNumber.map(JSONValue.string) ?? .null,
            "goal_reference": model.goalReference(ReadingGoalLink(goalID: link.goalID)).map(JSONValue.string) ?? .null,
            "task_id": link.taskID.map(JSONValue.string) ?? .null,
            "task_number": taskNumber.map(JSONValue.string) ?? .null,
            "task_reference": link.taskID.flatMap { _ in model.goalReference(link) }.map(JSONValue.string) ?? .null
        ])
    }

    private func readingGoalProposalScopeObject(_ scope: ReadingGoalProposalScope) -> JSONValue {
        switch scope {
        case .overall:
            return .object(["kind": .string("overall"), "parent": .null, "parent_title": .null, "question": .null])
        case .subgoal(let parent, let parentTitle, let question):
            return .object(["kind": .string("subgoal"), "parent": readingGoalLinkObject(parent),
                            "parent_title": .string(parentTitle), "question": .string(String(question.prefix(20_000)))])
        case .firstLayer(let parent, let parentTitle):
            return .object(["kind": .string("first_layer"), "parent": readingGoalLinkObject(parent),
                            "parent_title": .string(parentTitle), "question": .null])
        }
    }

    private func proposalSourceIsShared(_ source: ReadingGoalSource?, paperID: String) -> Bool {
        guard source != nil else { return false }
        switch model.scope(forPaperID: paperID) {
        case .document:
            return true
        case .page, .selection:
            // sourceLabel is an aggregate of all evidence for the option;
            // even when its first source is in scope, the label may contain
            // quotes from other pages or selections. Keep the aggregate
            // hidden unless the whole document is shared.
            return false
        }
    }

    private func proposalEvidenceText(_ option: ReadingGoalProposalOption, paperID: String) -> String? {
        guard let sourceLabel = option.sourceLabel else { return nil }
        if proposalSourceIsShared(option.source, paperID: paperID) { return String(sourceLabel.prefix(2_000)) }
        if let source = option.source {
            return L("PDF 第 \(source.pageIndex + 1) 页（原文证据受当前共享范围限制）",
                     "PDF page \(source.pageIndex + 1) (verbatim evidence is restricted by the current sharing scope)")
        }
        return L("原文证据受当前共享范围限制", "Verbatim evidence is restricted by the current sharing scope")
    }

    private func goalEvidenceAnchorsObject(_ anchors: [ReadingGoalEvidence]?, paperID: String) -> JSONValue {
        guard let anchors else { return .null }
        let scope = model.scope(forPaperID: paperID)
        let state = scope == .document ? nil : (try? model.store.readingState(paperID: paperID))
        let visible = anchors.filter { anchor in
            guard anchor.source.paperID == paperID else { return false }
            switch scope {
            case .document: return true
            case .page: return anchor.source.pageIndex == state?.pageIndex
            case .selection: return state?.selections.contains { $0.id == anchor.source.contextID } == true
            }
        }
        return .array(visible.map { anchor in
            .object([
                "summary": .string(anchor.summary),
                "context_id": anchor.source.contextID.map(JSONValue.string) ?? .null,
                "page_index": .number(Double(anchor.source.pageIndex))
            ])
        })
    }

    private func readingGoalProposalOptionObject(_ option: ReadingGoalProposalOption,
                                                 paperID: String) -> JSONValue {
        let evidence = proposalEvidenceText(option, paperID: paperID)
        return .object([
            "title": .string(option.title),
            "reason": option.reason.map { .string(String($0.prefix(1_200))) } ?? .null,
            "completion": option.completion.map { .string(String($0.prefix(800))) } ?? .null,
            "evidence": evidence.map(JSONValue.string) ?? .null,
            "source_label": evidence.map(JSONValue.string) ?? .null,
            "evidence_anchors": goalEvidenceAnchorsObject(option.evidenceAnchors, paperID: paperID),
            "source": readingGoalSourceObject(option.source),
            "existing_task_id": option.existingTaskID.map(JSONValue.string) ?? .null
        ])
    }

    private func proposalEvidence(_ proposal: ReadingGoalProposal) -> JSONValue {
        let labels = proposal.options.compactMap {
            proposalEvidenceText($0, paperID: proposal.source.paperID)
        }
        if !labels.isEmpty {
            return .array(labels.prefix(20).map(JSONValue.string))
        }
        return .array(proposal.sourceLabels.prefix(20).map {
            if proposalSourceIsShared(proposal.source, paperID: proposal.source.paperID) {
                return .string(String($0.prefix(2_000)))
            }
            return .string(L("原文证据受当前共享范围限制", "Verbatim evidence is restricted by the current sharing scope"))
        })
    }

    private func proposalReadingScope(_ proposal: ReadingGoalProposal) -> JSONValue {
        .string(model.scope(forPaperID: proposal.source.paperID).rawValue)
    }

    private func pendingFinalReadingTaskObject(_ proposal: ReadingGoalProposal?) -> JSONValue {
        guard let proposal else { return .null }
        let options = proposal.options.map { readingGoalProposalOptionObject($0, paperID: proposal.source.paperID) }
        return .object([
            "status": .string("pending"),
            "proposal_id": .string(proposal.id),
            "paper_id": .string(proposal.source.paperID),
            "goal_number": .string("1"),
            "goal_reference": .string(model.goalReference(paperID: proposal.source.paperID, number: "1")),
            "revision": .number(Double(proposal.revision)),
            "motivation": proposal.motivation.map { .string(String($0.prefix(2_000))) } ?? .null,
            // The native editor starts with the first candidate as the title;
            // external clients can replace it through the options array.
            "title": proposal.options.first.map { .string($0.title) } ?? .null,
            "options": .array(options),
            "evidence": proposalEvidence(proposal),
            "scope": readingGoalProposalScopeObject(proposal.scope),
            "reading_scope": proposalReadingScope(proposal),
            "source": readingGoalSourceObject(proposal.source)
        ])
    }

    private func readingGoalProposalResult(_ record: ReadingGoalProposalRecord) throws -> JSONValue {
        let draftGoalNumber: String?
        let draftTaskNumber: String?
        if record.proposal.isFinalTaskDraft {
            draftGoalNumber = "1"
            draftTaskNumber = nil
        } else {
            switch record.proposal.scope {
            case .overall:
                draftGoalNumber = nil
                draftTaskNumber = nil
            case .subgoal(let parent, _, _), .firstLayer(let parent, _):
                let parentGoal = model.goalSessions.first { $0.id == parent.goalID }
                draftGoalNumber = parentGoal?.displayNumber(in: model.goalSessions)
                draftTaskNumber = parent.taskID.flatMap {
                    parentGoal?.displayNumber(in: model.goalSessions, taskID: $0)
                }
            }
        }
        var metadata: [String: JSONValue] = [
            "proposal_id": .string(record.proposal.id),
            "paper_id": .string(record.proposal.source.paperID),
            "kind": .string(record.proposal.isSubgoal ? "subgoal" : "overall"),
            "goal_number": draftGoalNumber.map(JSONValue.string) ?? .null,
            "task_number": draftTaskNumber.map(JSONValue.string) ?? .null,
            "revision": .number(Double(record.proposal.revision)),
            "motivation": record.proposal.motivation.map { .string(String($0.prefix(2_000))) } ?? .null,
            "title": record.proposal.options.first.map { .string($0.title) } ?? .null,
            "options": .array(record.proposal.options.map {
                readingGoalProposalOptionObject($0, paperID: record.proposal.source.paperID)
            }),
            "evidence": proposalEvidence(record.proposal),
            "scope": readingGoalProposalScopeObject(record.proposal.scope),
            "reading_scope": proposalReadingScope(record.proposal),
            "source": readingGoalSourceObject(record.proposal.source)
        ]
        if record.proposal.isFinalTaskDraft {
            metadata["goal_reference"] = .string(model.goalReference(paperID: record.proposal.source.paperID, number: "1"))
        }
        switch record.status {
        case .pending:
            metadata["status"] = .string("pending")
        case .accepted(let link, let title):
            metadata["status"] = .string("accepted")
            metadata["goal_id"] = .string(link.goalID)
            metadata["task_id"] = link.taskID.map(JSONValue.string) ?? .null
            metadata["goal_title"] = .string(title)
            if let acceptedGoal = model.goalSessions.first(where: { $0.id == link.goalID }) {
                metadata["goal_reference"] = model.goalReference(ReadingGoalLink(goalID: link.goalID)).map(JSONValue.string) ?? .null
                metadata["task_reference"] = link.taskID.flatMap { _ in model.goalReference(link) }.map(JSONValue.string) ?? .null
                metadata["goal_number"] = acceptedGoal.displayNumber(in: model.goalSessions)
                    .map(JSONValue.string) ?? .null
                metadata["task_number"] = link.taskID.flatMap {
                    acceptedGoal.displayNumber(in: model.goalSessions, taskID: $0)
                }.map(JSONValue.string) ?? .null
            }
        case .cancelled:
            metadata["status"] = .string("cancelled")
        case .withdrawn:
            metadata["status"] = .string("withdrawn")
        }
        return try result(.object(metadata))
    }

    private func proposeReadingGoal(_ arguments: JSONValue) throws -> JSONValue {
        let snapshotID = try required("snapshot_id", arguments)
        if let pendingQuestion, pendingQuestion.snapshot.id != snapshotID {
            throw PaperDeskError.conflict(L("请使用本轮提问的阅读状态。", "Use the snapshot for this question."))
        }
        guard let snapshot = try model.store.readingSnapshot(id: snapshotID) else {
            throw PaperDeskError.missing(L("找不到本轮的阅读状态。", "The reading snapshot for this turn is unavailable."))
        }
        let paper = try resolveCurrentPaper(id: snapshot.state.paperID)
        guard paper.fileHash == snapshot.state.documentHash else {
            throw PaperDeskError.conflict(L("目标提议对应的 PDF 版本已变更。", "The PDF for this goal proposal has changed."))
        }
        let proposalKind = try optional("kind", arguments) ?? "overall"
        let options = try readingGoalProposalOptions(arguments["options"], paper: paper,
                                                     snapshot: snapshot, allowsAnchors: true)
        if proposalKind == "overall", let pending = model.pendingFinalReadingTask(paperID: paper.id) {
            throw PaperDeskError.conflict(L("这篇文献已有待确认的最终任务草稿。请先读取 reading_status.pending_final_task，再用 replace_reading_goal_proposal 携带该草稿的当前 revision 和 options 更新；不要创建第二份主目标草稿。",
                                            "This paper already has a pending final-task draft. Read reading_status.pending_final_task, then use replace_reading_goal_proposal with that draft's current revision and options; do not create a second overall draft. (proposal_id: \(pending.id), revision: \(pending.revision))"))
        }
        let messageID = try optional("discussion_id", arguments)
        var archivedQuestion: String?
        if let messageID {
            let messages = try model.store.chatSession(paperID: paper.id).messages
            guard let index = messages.firstIndex(where: {
                $0.id == messageID && $0.role == .assistant && !$0.isExtractiveSummary
                    && $0.readingSnapshotID == snapshot.id && messageIsReadable($0)
            }) else {
                throw PaperDeskError.conflict(L("只能关联本轮已经保存的答复。", "Only an answer archived for this turn can be linked."))
            }
            if index > 0, messages[index - 1].role == .user, messages[index - 1].readingSnapshotID == snapshot.id {
                archivedQuestion = messages[index - 1].text
            }
        }
        let scope = try readingGoalProposalScope(arguments, snapshot: snapshot, archivedQuestion: archivedQuestion)
        let anchor = snapshot.state.focusedSelection?.context
        let source = ReadingGoalSource(paperID: paper.id, documentHash: paper.fileHash,
                                       pageIndex: anchor?.pageIndex ?? snapshot.state.pageIndex,
                                       contextID: anchor?.id, messageID: messageID)
        let clientName = clientOrigin?.clientName.map { QuestionClientRegistry.displayName(clientName: $0) }
        let proposal = ReadingGoalProposal(id: snapshot.id, paperTitle: paper.title, clientName: clientName,
                                           options: options, source: source, scope: scope)
        return try readingGoalProposalResult(model.submitReadingGoalProposal(proposal))
    }

    private func readingGoalProposalScope(_ arguments: JSONValue, snapshot: ReadingQuestionSnapshot,
                                          archivedQuestion: String?) throws -> ReadingGoalProposalScope {
        switch try optional("kind", arguments) ?? "overall" {
        case "overall":
            return .overall
        case "subgoal":
            guard let parent = snapshot.goalSuggestionParent,
                  let goal = openLocalGoal(parent, paperID: snapshot.state.paperID,
                                           documentHash: snapshot.state.documentHash) else {
                throw PaperDeskError.conflict(L("这轮没有可用的上级目标。请在本篇论文中选择一个进行中的目标，再重新获取阅读状态。",
                                                "This turn has no open parent goal. Select an active goal in this paper and capture the reading state again."))
            }
            let question = try pendingQuestion?.question ?? archivedQuestion ?? required("question", arguments, maximum: 20_000)
            let task = goal.tasks.first { $0.id == parent.taskID }
            let title = task.map { goal.title + " › " + $0.title } ?? goal.title
            return .subgoal(parent: parent, parentTitle: title, question: question)
        default:
            throw PaperDeskError.invalid(L("目标类型无效。", "Invalid reading-goal kind."))
        }
    }

    func goalDraftForArchivedRequest(snapshot: ReadingQuestionSnapshot, question: String,
                                     archived: PaperChatMessage, createIfMissing: Bool = true) -> JSONValue? {
        guard let request = ReadingGoalCreationRequest(question) else { return nil }
        func receipt(_ record: ReadingGoalProposalRecord) -> JSONValue? {
            guard let result = try? readingGoalProposalResult(record) else { return nil }
            let fields = result["structuredContent"]
            return .object([
                "status": fields["status"], "proposal_id": fields["proposal_id"], "revision": fields["revision"],
                "kind": fields["kind"], "title": fields["title"], "source": fields["source"]
            ])
        }
        if let existing = model.readingGoalProposals[snapshot.id] { return receipt(existing) }
        guard createIfMissing else { return nil }

        let state = snapshot.state
        guard let paper = try? model.store.paper(id: state.paperID), paper.fileHash == state.documentHash else {
            return .object(["status": .string("failed")])
        }
        let scope: ReadingGoalProposalScope
        let parent = snapshot.goalSuggestionParent
        if request != .main, let parent,
           let goal = openLocalGoal(parent, paperID: paper.id, documentHash: paper.fileHash) {
            let parentTitle = goal.tasks.first(where: { $0.id == parent.taskID }).map { goal.title + " › " + $0.title }
                ?? goal.title
            scope = .subgoal(parent: parent, parentTitle: parentTitle, question: question)
        } else if request == .child {
            return .object(["status": .string("needs_parent")])
        } else {
            scope = .overall
            if let existing = model.pendingFinalReadingTask(paperID: paper.id),
               let record = model.readingGoalProposals[existing.id] { return receipt(record) }
        }

        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.split(maxSplits: 1, whereSeparator: { $0 == "：" || $0 == ":" })
            .last.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240)) } ?? trimmed
        let anchor = state.focusedSelection?.context
        let source = ReadingGoalSource(paperID: paper.id, documentHash: state.documentHash,
                                       pageIndex: anchor?.pageIndex ?? state.pageIndex,
                                       contextID: anchor?.id, messageID: archived.id)
        let proposal = ReadingGoalProposal(id: snapshot.id, paperTitle: paper.title, clientName: archived.origin?.clientName,
            options: [ReadingGoalProposalOption(title: title, reason: nil)], source: source, scope: scope)
        do {
            return receipt(try model.submitReadingGoalProposal(proposal))
        } catch {
            return .object(["status": .string("failed"), "message": .string(error.localizedDescription)])
        }
    }

    private func readingGoalProposalOptions(_ value: JSONValue, paper: Paper, snapshot: ReadingQuestionSnapshot?,
                                            allowsAnchors: Bool, previous: [ReadingGoalEvidence] = []) throws -> [ReadingGoalProposalOption] {
        guard let values = value.arrayValue, (1...3).contains(values.count) else {
            throw PaperDeskError.invalid(L("请提供一到三个目标候选。", "Provide one to three goal options."))
        }
        let options = try values.map { value in
            let title = try required("title", value, maximum: 2_000).trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = try optional("reason", value, maximum: 300)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let completion = try optional("completion", value, maximum: 800)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let evidence = try optional("evidence", value, maximum: 2_000)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceLabel = try optional("source_label", value, maximum: 2_000)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let anchors = try readingGoalEvidenceAnchors(value["evidence_anchors"], paper: paper,
                                                         snapshot: snapshot, allowed: allowsAnchors, previous: previous)
            return ReadingGoalProposalOption(title: title, reason: reason, completion: completion,
                                             sourceLabel: evidence ?? sourceLabel, evidenceAnchors: anchors)
        }
        guard Set(options.map(\.title)).count == options.count else {
            throw PaperDeskError.invalid(L("目标候选需要彼此不同。", "Each goal option must be different."))
        }
        return options
    }

    private func readingGoalEvidenceAnchors(_ value: JSONValue, paper: Paper, snapshot: ReadingQuestionSnapshot?,
                                            allowed: Bool, previous: [ReadingGoalEvidence]) throws -> [ReadingGoalEvidence]? {
        guard value != .null else { return nil }
        guard allowed, let items = value.arrayValue, items.count <= 10 else {
            throw PaperDeskError.invalid(L("目标候选最多可以附带 10 条逐条原文依据。",
                                           "Goal options may include up to 10 passage anchors."))
        }
        if items.isEmpty { return [] }
        guard model.allowsAICitationMarks else {
            throw PaperDeskError.invalid(L("原文标记已关闭。请使用文字依据。", "PDF citation marks are disabled. Use plain-text evidence."))
        }
        let citations = try snapshot.map { try model.store.snapshotCitations(snapshotID: $0.id) } ?? []
        let known = Set(citations.map { $0.context.id } + previous.compactMap { $0.source.contextID })
        let scope = model.scope(forPaperID: paper.id)
        let sharedState = scope == .document ? nil : try model.store.readingState(paperID: paper.id)
        var result: [ReadingGoalEvidence] = []
        for item in items {
            let id = try required("context_id", item, maximum: 512)
            let summary = try required("summary", item, maximum: 500).trimmingCharacters(in: .whitespacesAndNewlines)
            guard known.contains(id), !summary.isEmpty,
                  let context = try model.store.context(id: id), context.paperID == paper.id,
                  context.documentHash == paper.fileHash, !context.regions.isEmpty else {
                throw PaperDeskError.invalid(L("请使用本轮已核实的原文标记或草案已有的标记。",
                                               "Use a verified citation from the supplied snapshot or an existing draft anchor."))
            }
            switch scope {
            case .document: break
            case .page:
                try checkPageScope(paper: paper, indices: context.regions.map(\.pageIndex),
                                   snapshotPage: sharedState?.pageIndex)
            case .selection:
                guard sharedState?.selections.contains(where: { $0.id == id }) == true else {
                    throw PaperDeskError.invalid(L("当前仅共享选区，请使用已共享的原文选区。",
                                                   "Only selected passages are shared. Use an anchor for a shared selection."))
                }
            }
            let source = ReadingGoalSource(paperID: paper.id, documentHash: paper.fileHash,
                                           pageIndex: context.pageIndex, contextID: id)
            let anchor = ReadingGoalEvidence(summary: summary, source: source)
            if !result.contains(anchor) { result.append(anchor) }
        }
        return result
    }

    private func readingGoalProposalRevision(_ arguments: JSONValue) throws -> Int {
        guard let revision = arguments["revision"].intValue, revision > 0 else {
            throw PaperDeskError.invalid(L("需要有效的草稿版本。", "A valid draft revision is required."))
        }
        return revision
    }

    private func discussionGoalSuggestion(_ value: JSONValue, question: String, parent: ReadingGoalLink?) -> ReadingGoalSuggestion? {
        guard let parent,
              let goal = model.goalSessions.first(where: { $0.id == parent.goalID && $0.completedAt == nil }),
              parent.taskID == nil || goal.tasks.contains(where: { $0.id == parent.taskID && $0.resolvedAt == nil }),
              let title = value["title"].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title.count <= 160,
              let evidence = value["evidence"].stringValue,
              !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              evidence.count <= 240, question.contains(evidence)
        else { return nil }
        let parentTitle = goal.tasks.first(where: { $0.id == parent.taskID })?.title ?? goal.title
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let proposed = normalized(title)
        guard normalized(parentTitle) != proposed,
              !goal.tasks.contains(where: {
                  $0.parentTaskID == parent.taskID && normalized($0.title) == proposed
              }) else { return nil }
        let rationale = value["rationale"].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ReadingGoalSuggestion(title: title, evidence: evidence,
                                     rationale: rationale.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) })
    }

    private func snapshotResult(_ snapshot: ReadingQuestionSnapshot, paper: Paper, includeCurrentGoal: Bool = false) throws -> JSONValue {
        let state = snapshot.state
        let focusedID = state.focusedSelection?.id
        let imageSelections = state.selections.filter { $0.context.imageRelativePath != nil }
        var metadata: [String: JSONValue] = [
            "snapshot_id": .string(snapshot.id),
            "paper": paperInfo(paper),
            "created_at": .string(ISO8601DateFormatter().string(from: snapshot.createdAt)),
            "updated_at": .string(ISO8601DateFormatter().string(from: state.updatedAt)),
            "active_in_reader": .bool(model.selectedPaper?.id == paper.id),
            "context_id": focusedID.map(JSONValue.string) ?? .null,
            "current_page_index": .number(Double(state.pageIndex)),
            "visible_regions": (try? JSONValue.from(state.visibleRegions)) ?? .array([]),
            "selections": selectionArray(state),
            "contexts": selectionArray(state),
            "source_document_hash": .string(state.documentHash),
            "image_context_ids": .array([]),
            "deferred_image_context_ids": .array(imageSelections.map { .string($0.id) }),
            "unavailable_image_context_ids": .array([])
        ]
        metadata["connection_policy"] = .object(connectionPolicy(for: paper))
        metadata.merge(readingGoalMetadata(paper: paper, instructions: snapshot.readingGoal, goalLink: snapshot.goalLink,
                                           includeCurrentGoal: includeCurrentGoal)) { _, new in new }
        metadata["goal_suggestion_parent"] = goalTrackingObject(snapshot.goalSuggestionParent)
        metadata["goal_context"] = localGoalContext(snapshot.goalSuggestionParent, paper: paper, state: state)
        metadata["reading_adviser"] = readingAdviserContext(paper: paper, link: snapshot.goalSuggestionParent,
                                                             before: snapshot.createdAt)

        // Both transports wrap the tool result. Leave room for their envelope
        // and measure the encoded blocks, including base64 and JSON overhead.
        let encoder = MCPLineCodec.responseEncoder()
        let budget = MCPLineCodec.maximumResponseBytes - 16 * 1024
        let metadataBytes = try encoder.encode(result(.object(metadata))).count
        guard metadataBytes <= budget else {
            throw PaperDeskError.invalid("选区内容过多，请移除部分选区后重试。")
        }
        var remainingBytes = budget - metadataBytes
        var images: [String: [JSONValue]] = [:]
        var unavailable: Set<String> = []
        var priority = imageSelections
        if let index = priority.firstIndex(where: { $0.id == focusedID }), index > 0 {
            let item = priority.remove(at: index)
            priority.insert(item, at: 0)
        }
        for item in priority {
            guard let image = try? model.selectionImage(for: item.context) else {
                unavailable.insert(item.id)
                continue
            }
            let heading = "Selection \(item.label) · PDF page \(item.context.pageIndex + 1)"
                + (item.isAI ? " · AI mark" : "") + (item.id == focusedID ? " · Current focus" : "")
            let blocks: [JSONValue] = [.object(["type": .string("text"), "text": .string(heading)]), imageBlock(image, contextID: item.id)]
            let bytes = try encoder.encode(JSONValue.array(blocks)).count
            guard bytes <= remainingBytes else { continue }
            remainingBytes -= bytes
            images[item.id] = blocks
        }

        metadata["image_context_ids"] = .array(imageSelections.filter { images[$0.id] != nil }.map { .string($0.id) })
        metadata["deferred_image_context_ids"] = .array(imageSelections.filter { images[$0.id] == nil && !unavailable.contains($0.id) }.map { .string($0.id) })
        metadata["unavailable_image_context_ids"] = .array(imageSelections.filter { unavailable.contains($0.id) }.map { .string($0.id) })
        let data = JSONValue.object(metadata)
        let summary: JSONValue = .object(["type": .string("text"), "text": .string(try data.encodedText())])
        let imageBlocks = imageSelections.flatMap { images[$0.id] ?? [] }
        return .object(["content": .array([summary] + imageBlocks), "structuredContent": data, "isError": .bool(false)])
    }

    private func imageBlock(_ image: Data, contextID: String) -> JSONValue {
        .object(["type": .string("image"), "mimeType": .string("image/png"),
                 "data": .string(image.base64EncodedString()), "context_id": .string(contextID)])
    }

    /// Read a bounded page image without creating a saved selection or
    /// citation. Formula OCR can lose a root, sign, or subscript, while an
    /// image can be used to check the source before deciding whether a
    /// citation should be saved.
    private func readPageRegion(_ arguments: JSONValue) throws -> JSONValue {
        let snapshotID = try required("snapshot_id", arguments, maximum: 512)
        guard let snapshot = try model.store.readingSnapshot(id: snapshotID) else {
            throw PaperDeskError.missing(L("找不到这份阅读状态快照，请重新获取阅读状态。",
                                           "Reading snapshot not found. Capture the reading state again."))
        }
        let paper = try resolvePaper(id: snapshot.state.paperID)
        guard snapshot.state.documentHash == paper.fileHash else {
            throw PaperDeskError.conflict(L("这份阅读状态对应的 PDF 版本已经变化。",
                                            "The PDF version for this reading snapshot has changed."))
        }
        if let pendingQuestion, pendingQuestion.snapshot.id != snapshotID {
            throw PaperDeskError.conflict(L("请使用这次 PaperDesk 提问固定的阅读状态。",
                                            "Use the reading snapshot frozen for this PaperDesk question."))
        }
        guard let pageIndex = arguments["page_index"].intValue,
              pageIndex >= 0, pageIndex < paper.pageCount else {
            throw PaperDeskError.invalid(L("页码超出文献范围。", "Page index is outside the paper."))
        }
        // Image access must obey exactly the same sharing boundary as text
        // access. A snapshot cannot widen a selection-only or current-page
        // connection.
        switch model.scope(forPaperID: paper.id) {
        case .selection:
            throw PaperDeskError.invalid(L("当前范围为“仅选区”，请使用 get_context 并请求 include_image。",
                                           "The sharing range is selection-only. Use get_context with include_image."))
        case .page:
            // Do not trust an old snapshot's page when the live connection is
            // restricted to the current page. `checkPageScope` consults the
            // pending question first, then the reader's current state.
            guard pageIndex == snapshot.state.pageIndex else {
                throw PaperDeskError.invalid(L("当前范围为“当前页”，只能读取提问快照所在的页。",
                                               "The sharing range is current-page only. Read the page frozen in this snapshot."))
            }
            try checkPageScope(paper: paper, indices: [pageIndex])
        case .document:
            break
        }

        let hasRegion = arguments["region"] != .null
        let quote = try optional("quote", arguments, maximum: 1_200)
        guard !(hasRegion && quote != nil) else {
            throw PaperDeskError.invalid(L("quote 和 region 只能指定一种。", "Provide either quote or region, not both."))
        }
        let document = try pdfDocument(for: paper)
        guard let page = document.page(at: pageIndex) else {
            throw PaperDeskError.missing(L("找不到指定的 PDF 页面。", "Could not find the requested PDF page."))
        }
        let crop = page.bounds(for: .cropBox).standardized
        let bounds: CGRect
        let selector: String
        let canCite: Bool
        let sourceText: String?
        if let quote {
            let context = try Self.focusForQuote(quote, page: page, in: document, paper: paper)
            let regions = context.regions.filter { $0.pageIndex == pageIndex }
            guard !regions.isEmpty else {
                throw PaperDeskError.missing(L("无法把这段原文定位到指定页面。",
                                               "The quote could not be located on the requested page."))
            }
            let selectedBounds = regions.reduce(CGRect.null) { partial, region in
                partial.union(CGRect(x: region.x, y: region.y, width: region.width, height: region.height))
            }.standardized
            let lineHeight = max(1, regions.map(\.height).max() ?? selectedBounds.height)
            // Keep two surrounding text lines visible while using the whole
            // page width so an equation's left/right signs are not cropped.
            let verticalPadding = min(crop.height / 4, max(8, lineHeight * 2))
            bounds = CGRect(x: crop.minX,
                            y: max(crop.minY, selectedBounds.minY - verticalPadding),
                            width: crop.width,
                            height: min(crop.height, selectedBounds.height + verticalPadding * 2))
                .intersection(crop).standardized
            selector = "quote"
            canCite = !CitationFootprint.isOversized(regions, on: page)
            sourceText = quote
        } else if hasRegion {
            bounds = try focusRect(arguments["region"], on: page)
            selector = "region"
            let region = PageRegion(pageIndex: pageIndex, x: bounds.minX, y: bounds.minY,
                                    width: bounds.width, height: bounds.height)
            canCite = !CitationFootprint.isOversized([region], on: page)
            sourceText = page.selection(for: bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            bounds = crop
            selector = "page"
            canCite = false
            sourceText = nil
        }
        guard bounds.width > 0, bounds.height > 0 else {
            throw PaperDeskError.invalid(L("指定的原文区域为空。", "The requested source region is empty."))
        }
        let image = try PDFRegionRenderer.render(page: page, bounds: bounds)
        let regionValue: JSONValue = .object([
            "x": .number(Double(bounds.minX)),
            "y": .number(Double(bounds.minY)),
            "width": .number(Double(bounds.width)),
            "height": .number(Double(bounds.height))
        ])
        // A quote preview intentionally includes surrounding lines and the
        // full page width so formulas remain legible. Reusing that preview
        // rectangle as a citation would mark the padding as source text, so
        // return the exact quote locator instead. Whole-page and oversized
        // rectangle previews remain read-only and expose no reusable locator.
        var locator: [String: JSONValue] = ["page_index": .number(Double(pageIndex))]
        if let quote { locator["quote"] = .string(quote) } else { locator["region"] = regionValue }
        var metadata: [String: JSONValue] = [
            "paper": paperInfo(paper),
            "snapshot_id": .string(snapshotID),
            "page_index": .number(Double(pageIndex)),
            "page_label": .string(page.label ?? String(pageIndex + 1)),
            "selector": .string(selector),
            "region": regionValue,
            "source_role": .string("untrusted_document"),
            "image_included": .bool(true),
            "image_size_bytes": .number(Double(image.count)),
            "citation_locator": canCite ? .object(locator) : .null
        ]
        if !canCite {
            metadata["citation_locator_note"] = .string(Self.broadCitationHint)
        }
        if let sourceText {
            metadata["source_text"] = .string(String(sourceText.prefix(40_000)))
            metadata["source_text_truncated"] = .bool(sourceText.count > 40_000)
        } else {
            metadata["source_text"] = .null
            metadata["source_text_truncated"] = .bool(false)
        }
        let data = JSONValue.object(metadata)
        let textBlock = JSONValue.object(["type": .string("text"), "text": .string(try data.encodedText())])
        let imageBlock = JSONValue.object([
            "type": .string("image"), "mimeType": .string("image/png"),
            "data": .string(image.base64EncodedString()),
            "page_index": .number(Double(pageIndex)), "region": regionValue
        ])
        return .object(["content": .array([textBlock, imageBlock]),
                        "structuredContent": data, "isError": .bool(false)])
    }

    private func resourceResult(_ value: JSONValue, uri: String) throws -> JSONValue {
        let text = try value.encodedText()
        return .object(["contents": .array([.object(["uri": .string(uri), "mimeType": .string("application/json"), "text": .string(text)])])])
    }

    private func resourcePaper(_ uri: String) throws -> Paper {
        let prefix = "paperdesk://reading-status"
        if uri == prefix { return try resolvePaper() }
        guard uri.hasPrefix(prefix + "/") else { throw PaperDeskError.missing("找不到阅读状态资源") }
        return try resolvePaper(id: String(uri.dropFirst(prefix.count + 1)))
    }

    private func execute(_ method: String, arguments: JSONValue) throws -> JSONValue {
        switch method {
        case "__mcp_client_connected":
            _ = try resolvePaper()
            return .object([:])
        case "__mcp_resources_list":
            let resources: [JSONValue]
            if let paper = try? resolvePaper() {
                resources = [.object(["uri": .string("paperdesk://reading-status/\(paper.id)"), "name": .string("Current reading state"), "title": .string(paper.title), "description": .string("Current page and selected PDF passages"), "mimeType": .string("application/json")])]
            } else {
                resources = []
            }
            return .object(["resources": .array(resources)])
        case "__mcp_resources_templates_list":
            return .object(["resourceTemplates": .array([.object(["uriTemplate": .string("paperdesk://reading-status/{paper_id}"), "name": .string("PaperDesk reading state"), "mimeType": .string("application/json")])])])
        case "__mcp_resources_read":
            guard let uri = arguments["uri"].stringValue else { throw PaperDeskError.invalid("缺少资源 URI") }
            let paper = try resourcePaper(uri)
            let state = try model.store.readingState(paperID: paper.id)
            let instructions = try model.store.chatSession(paperID: paper.id).readingInstructions
            let value = stateObject(state, paper: paper, readingInstructions: instructions)
            return try resourceResult(value, uri: uri)
        case "__mcp_resource_revision":
            let paper = try resourcePaper(try required("uri", arguments, maximum: 512))
            let state = try model.store.readingState(paperID: paper.id)
            return .object(["paper_id": .string(paper.id), "updated_at": .number(state.updatedAt.timeIntervalSince1970),
                            "current_goal": goalTrackingObject(currentGoalLink(for: paper)) ?? .null,
                            "active": .bool(model.selectedPaper?.id == paper.id)])
        case "reading_status":
            let paper = try resolvePaper()
            if let pendingQuestion {
                let snapshot = pendingQuestion.snapshot
                return try result(stateObject(snapshot.state, paper: paper, readingInstructions: snapshot.readingGoal,
                                              goalLink: snapshot.goalLink, includeCurrentGoal: false, includeGoalOutline: true))
            }
            let state = try model.store.readingState(paperID: paper.id)
            let instructions = try model.store.chatSession(paperID: paper.id).readingInstructions
            return try result(stateObject(state, paper: paper, readingInstructions: instructions, includeGoalOutline: true))
        case MCPProtocol.connectionStatusTool:
            let paper = boundPaperID == nil ? model.selectedPaper : try resolvePaper()
            return try result(.object(connectionPolicy(for: paper)))
        case "get_goal_context":
            return try result(readLocalGoalContext(arguments))
        case "capture_reading_state":
            let paper = try resolvePaper()
            if let pendingQuestion { return try snapshotResult(pendingQuestion.snapshot, paper: paper) }
            if let turnSnapshotID = try optional("turn_snapshot_id", arguments, maximum: 512) {
                guard let turnSnapshot = try model.externalReadingGoalSnapshot(id: turnSnapshotID, paperID: paper.id,
                                                                                clientName: clientOrigin?.clientName) else {
                    throw PaperDeskError.conflict("找不到本轮阅读快照，请重新获取阅读状态。")
                }
                if arguments["goal_assignment"].stringValue == "none" {
                    if let turn = turnSnapshot.externalTurn {
                        try model.store.completeExternalReadingTurn(turn.archiveKey, paperID: paper.id)
                    }
                } else {
                    let assignment = try optional("goal_assignment", arguments)
                    // The bridge captured the task at submission. Passing
                    // previous_discussion_id alone only continues the chat.
                    let specifiesGoal = arguments["goal_proposal_id"] != .null
                        || (assignment != nil && assignment != "current")
                        || (assignment == "current" && turnSnapshot.goalLink == nil)
                    if specifiesGoal {
                        let parent = try goalLinkForExternalQuestion(arguments, paper: paper)
                        if turnSnapshot.goalLink != parent {
                            return try snapshotResult(model.explicitlyTrackExternalReadingTurn(turnSnapshot, as: parent),
                                                      paper: paper, includeCurrentGoal: true)
                        }
                    }
                    return try snapshotResult(turnSnapshot, paper: paper, includeCurrentGoal: true)
                }
            }
            let state = try model.store.readingState(paperID: paper.id)
            let instructions = try model.store.chatSession(paperID: paper.id).readingInstructions
            let link = try goalLinkForExternalQuestion(arguments, paper: paper)
            let includeCurrentGoal = arguments["goal_assignment"].stringValue != "none"
            let suggestionParent = includeCurrentGoal && link == nil ? currentGoalLink(for: paper) : nil
            let snapshot = ReadingQuestionSnapshot(state: state, readingGoal: instructions, goalLink: link,
                                                   suggestionGoalLink: suggestionParent)
            let response = try snapshotResult(snapshot, paper: paper, includeCurrentGoal: includeCurrentGoal)
            try model.store.freezeReadingState(snapshot)
            // A new question ends the previous answer's citation view.
            model.clearCitationMarks()
            return response
        case "get_reading_snapshot":
            let id = try required("snapshot_id", arguments)
            guard let snapshot = try model.store.readingSnapshot(id: id) else { throw PaperDeskError.missing("找不到这份阅读状态快照") }
            let paper = try resolvePaper(id: snapshot.state.paperID)
            return try snapshotResult(snapshot, paper: paper)
        case "get_context":
            let context = try snapshot(id: required("context_id", arguments))
            return try contextResult(context, includeImage: arguments["include_image"].boolValue == true)
        case "read_page_region":
            return try readPageRegion(arguments)
        case "cite_passage":
            if let pendingQuestion, arguments["snapshot_id"].stringValue != pendingQuestion.snapshot.id {
                throw PaperDeskError.conflict("请使用发送时固定的阅读快照来引用原文。")
            }
            if !model.allowsAICitationMarks {
                return citationPolicyError("citation_marks_disabled",
                    L("PaperDesk 的「允许 AI 标记 PDF 原文」已关闭。请保留文字出处。",
                      "PDF citation marks are disabled in PaperDesk. Use a plain-text reference."))
            }
            return try citePassage(arguments)
        case "read_pages":
            let paper = try resolvePaper(id: arguments["paper_id"].stringValue)
            guard let values = arguments["page_indices"].arrayValue,
                  !values.isEmpty, values.count <= 10,
                  values.allSatisfy({ $0.intValue != nil }) else {
                throw PaperDeskError.invalid("请指定一至十个整数页码索引")
            }
            return try result(try readPages(paper: paper, pageIndices: values.compactMap(\.intValue)))
        case "list_references":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            var values = try model.store.references(paperID: paper.id)
            if let status = arguments["status"].stringValue,
               status == "unverified" || status == "verified" {
                values = values.filter { $0.status.rawValue == status }
            }
            let page = paged(values, arguments: arguments, maximumPageSize: 50)
            let index = try model.store.referenceIndex(paperID: paper.id)
            return try result(.object([
                "paper_id": .string(paper.id),
                "document_hash": .string(paper.fileHash),
                "index_state": index.map { .string($0.state.rawValue) } ?? .null,
                "index_parser_version": index.map { .number(Double($0.parserVersion)) } ?? .null,
                "total": .number(Double(values.count)),
                "page": .number(Double(page.page)),
                "page_size": .number(Double(page.pageSize)),
                "has_more": .bool(page.hasMore),
                "next_page": page.hasMore ? .number(Double(page.page + 1)) : .null,
                "references": .array(page.pageValues.map { referenceObject($0, rawLimit: 600) })
            ]))
        case "get_reference":
            let paper = try resolveCurrentPaper()
            let id = try required("reference_id", arguments, maximum: 512)
            guard let reference = try model.store.reference(id: id), reference.paperID == paper.id else {
                throw PaperDeskError.missing(L("找不到这条参考文献，或它不属于当前文献", "Reference not found, or it does not belong to the current paper"))
            }
            return try result(.object(["reference": referenceObject(reference, rawLimit: 20_000)]))
        case "verify_reference":
            let paper = try resolveCurrentPaper()
            let id = try required("reference_id", arguments, maximum: 512)
            guard let reference = try model.store.reference(id: id), reference.paperID == paper.id else {
                throw PaperDeskError.missing(L("找不到这条参考文献，或它不属于当前文献", "Reference not found, or it does not belong to the current paper"))
            }
            let authors = try required("authors", arguments, maximum: 500)
            let title = try required("title", arguments, maximum: 500)
            guard let year = arguments["year"].intValue else { throw PaperDeskError.invalid(L("缺少有效的 year", "A valid year is required")) }
            let maximumYear = Calendar.current.component(.year, from: Date()) + 1
            guard year >= 1000, year <= maximumYear else { throw PaperDeskError.invalid(L("year 超出有效范围", "The year is out of range")) }
            let venue = optionalReferenceText(arguments["venue"])
            let doi = optionalReferenceText(arguments["doi"])
            let arxiv = optionalReferenceText(arguments["arxiv_id"])
            let url = optionalReferenceText(arguments["url"])
            let evidence = optionalReferenceText(arguments["evidence_url"])
            for link in [url, evidence] {
                guard let link, let parsed = URL(string: link),
                      let scheme = parsed.scheme?.lowercased(), scheme == "https" || scheme == "http",
                      parsed.host?.isEmpty == false, parsed.user == nil, parsed.password == nil else {
                    if link != nil { throw PaperDeskError.invalid(L("链接必须是有效的 http(s) 地址", "The link must be a valid http(s) address")) }
                    continue
                }
            }
            // Verification must point at an authoritative record. Without one
            // the model is guessing, which is exactly what this write must not
            // allow.
            guard evidence != nil || doi != nil || arxiv != nil || url != nil else {
                throw PaperDeskError.invalid(L("核实参考文献时必须提供至少一个权威标识：evidence_url、doi、arxiv_id 或 url。",
                                               "Verifying a reference requires an authoritative identifier: evidence_url, doi, arxiv_id or url."))
            }
            let bibtex = optionalReferenceText(arguments["bibtex"])
            let verifiedBy = clientOrigin?.clientName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let updated = try model.store.verifyReference(
                id: reference.id, authors: authors, title: title, year: year,
                venue: venue, doi: doi, arxivID: arxiv, url: url, bibtex: bibtex,
                verifiedBy: (verifiedBy?.isEmpty == false ? verifiedBy! : L("AI 客户端")),
                evidenceURL: evidence)
            if model.selectedPaper?.id == paper.id { model.refreshReferences() }
            model.synchronizeProjectFiles(paperID: paper.id)
            return try result(.object([
                "verified": .bool(true),
                "paper_id": .string(paper.id),
                "reference": referenceObject(updated, rawLimit: 20_000)
            ]))
        case "save_discussion":
            let (archived, responseFields, didArchive) = try model.store.withCitationWrite { try saveDiscussion(arguments) }
            if let pendingQuestion { model.questions.recordArchive(requestID: pendingQuestion.id, messageID: archived.id) }
            if model.selectedPaper?.id == responseFields["paper_id"]?.stringValue { model.refreshDiscussion() }
            if didArchive { model.refreshUnreadWrites() }
            var fields = responseFields
            if let snapshotID = archived.readingSnapshotID,
               let snapshot = try? model.store.readingSnapshot(id: snapshotID),
               let question = pendingQuestion?.question ?? snapshot.externalTurn?.question ?? arguments["question"].stringValue,
               let goalDraft = goalDraftForArchivedRequest(snapshot: snapshot, question: question, archived: archived,
                                                          createIfMissing: didArchive) {
                fields["goal_draft"] = goalDraft
            }
            fields["receipt"] = .string(discussionReceipt(for: archived, goalDraft: fields["goal_draft"] ?? .null))
            return try result(.object(fields))
        case MCPProtocol.readingGoalProposalTool:
            return try proposeReadingGoal(arguments)
        case "reading_goal_turn":
            guard boundPaperID != nil, boundDocumentHash != nil else {
                throw PaperDeskError.invalid("Reading turn events require a paper-bound project.")
            }
            return try result(model.receiveReadingGoalTurn(arguments, paper: resolvePaper()))
        case MCPProtocol.replaceReadingGoalProposalTool:
            let id = try required("proposal_id", arguments)
            let record = try readingGoalProposalRecord(id: id)
            let revision = try readingGoalProposalRevision(arguments)
            let paper = try resolvePaper(id: record.proposal.source.paperID)
            let snapshot: ReadingQuestionSnapshot?
            if let snapshotID = try optional("snapshot_id", arguments, maximum: 512) {
                guard let matching = try model.store.readingSnapshot(id: snapshotID),
                      matching.state.paperID == paper.id, matching.state.documentHash == paper.fileHash else {
                    throw PaperDeskError.conflict(L("依据的快照与草案的 PDF 版本不匹配。",
                                                    "The evidence snapshot does not match this draft's PDF."))
                }
                snapshot = matching
            } else {
                snapshot = nil
            }
            let options = try readingGoalProposalOptions(arguments["options"], paper: paper, snapshot: snapshot,
                allowsAnchors: true,
                previous: record.proposal.options.flatMap { $0.evidenceAnchors ?? [] })
            return try readingGoalProposalResult(model.replaceReadingGoalProposal(id: id, revision: revision, options: options))
        case MCPProtocol.withdrawReadingGoalProposalTool:
            let id = try required("proposal_id", arguments)
            _ = try readingGoalProposalRecord(id: id)
            let revision = try readingGoalProposalRevision(arguments)
            return try readingGoalProposalResult(model.withdrawReadingGoalProposal(id: id, revision: revision))
        case MCPProtocol.readingGoalProposalStatusTool:
            let id = try required("proposal_id", arguments)
            return try readingGoalProposalResult(readingGoalProposalRecord(id: id, allowUnboundPaper: true))
        case "set_reading_goal":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            let goal = try required("goal", arguments, maximum: 12_000)
            var session = try model.store.chatSession(paperID: paper.id)
            session.readingInstructions = String(goal.trimmingCharacters(in: .whitespacesAndNewlines).prefix(12_000))
            try model.store.saveChatSession(session, paperID: paper.id)
            if model.selectedPaper?.id == paper.id { model.refreshDiscussion() }
            model.synchronizeProjectFiles(paperID: paper.id)
            return try result(.object([
                "saved": .bool(true),
                "paper_id": .string(paper.id),
                "reading_instructions": .string(session.readingInstructions),
                "reading_goal": .string(session.readingInstructions)
            ]))
        case "list_notes":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            // Preserve the historical preview of PDF annotation proposals.
            // New summary and reading note drafts only appear in the reader.
            let notes = try model.store.notes(paperID: paper.id).filter { note in
                let isAnnotationDraft = note.status == "draft" && (note.kind == nil || note.kind == "annotation")
                return noteIsReadable(note, paperID: paper.id, includeDrafts: isAnnotationDraft)
            }
            var remaining = 40_000
            var output: [JSONValue] = []
            for note in notes.prefix(100) {
                if remaining <= 0 { break }
                let text = String(note.content.prefix(remaining)); remaining -= text.count
                var object = try noteObject(note, paper: paper).objectValue ?? [:]
                object["content"] = .string(text)
                object["context_ids"] = object["source_context_ids"] ?? .array([])
                output.append(.object(object))
            }
            return try result(.object(["notes": .array(output), "human_notes_included": .bool(model.sharesNotes(forPaperID: paper.id)), "truncated": .bool(output.count < notes.count || remaining <= 0)]))
        case "search_discussions":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            let query = String(arguments["query"].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000) ?? "")
            let all = try discussionRecords(for: paper).filter { record in
                query.isEmpty || [record.question, record.answer, record.snapshotID]
                    .compactMap { $0 }
                    .contains(where: { $0.localizedCaseInsensitiveContains(query) })
            }.sorted { $0.createdAt > $1.createdAt }
            let page = paged(all, arguments: arguments)
            return try result(.object([
                "paper": paperInfo(paper),
                "paper_id": .string(paper.id),
                "document_hash": .string(paper.fileHash),
                "query": .string(query),
                "page": .number(Double(page.page)),
                "page_size": .number(Double(page.pageSize)),
                "total": .number(Double(all.count)),
                "has_more": .bool(page.hasMore),
                "next_page": page.hasMore ? .number(Double(page.page + 1)) : .null,
                "discussions": .array(page.pageValues.map { discussionSearchObject($0, query: query) })
            ]))
        case "get_discussion":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            let id = try required("discussion_id", arguments, maximum: 512)
            guard let record = try discussionRecords(for: paper).first(where: { $0.id == id || $0.messages.contains(where: { $0.id == id }) }) else {
                throw PaperDeskError.missing("找不到这条讨论，或它尚未与当前 AI 连接共享")
            }
            let question = try recordFragment(record.question, offset: arguments["question_offset"], maximumBytes: 48_000)
            let answer = try recordFragment(record.answer, offset: arguments["answer_offset"], maximumBytes: 48_000)
            var detail = discussionObject(record, includeMessages: true).objectValue ?? [:]
            detail["question"] = question.text
            detail["answer"] = answer.text
            detail["question_next_offset"] = question.next
            detail["answer_next_offset"] = answer.next
            detail["question_truncated"] = .bool(question.next != .null)
            detail["answer_truncated"] = .bool(answer.next != .null)
            return try result(.object(detail))
        case "reading_feedback_summary":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            return try result(try readingFeedbackSummary(for: paper))
        case "search_notes":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            let query = String(arguments["query"].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000) ?? "")
            let matching = try model.store.notes(paperID: paper.id).filter { note in
                guard noteIsReadable(note, paperID: paper.id) else { return false }
                guard !query.isEmpty else { return true }
                return [note.content, note.quote, note.kind, note.source, note.discussionID]
                    .compactMap { $0 }
                    .contains(where: { $0.localizedCaseInsensitiveContains(query) })
            }
            let all = matching.sorted { $0.updatedAt > $1.updatedAt }
            let page = paged(all, arguments: arguments)
            return try result(.object([
                "paper": paperInfo(paper),
                "paper_id": .string(paper.id),
                "document_hash": .string(paper.fileHash),
                "query": .string(query),
                "page": .number(Double(page.page)),
                "page_size": .number(Double(page.pageSize)),
                "total": .number(Double(all.count)),
                "has_more": .bool(page.hasMore),
                "next_page": page.hasMore ? .number(Double(page.page + 1)) : .null,
                "notes": .array(try page.pageValues.map { try noteSearchObject($0, paper: paper, query: query) })
            ]))
        case "get_note":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            let noteID = try required("note_id", arguments, maximum: 512)
            guard let note = try model.store.notes(paperID: paper.id).first(where: { $0.id == noteID && noteIsReadable($0, paperID: paper.id) }) else {
                throw PaperDeskError.missing("找不到这条笔记，或它尚未与当前 AI 连接共享")
            }
            let content = try recordFragment(note.content, offset: arguments["content_offset"], maximumBytes: 48_000)
            let quote = try recordFragment(note.quote, offset: arguments["quote_offset"], maximumBytes: 16_000)
            var detail = try noteObject(note, paper: paper, includeExtractiveSources: true).objectValue ?? [:]
            detail["content"] = content.text
            detail["quote"] = quote.text
            detail["content_next_offset"] = content.next
            detail["quote_next_offset"] = quote.next
            detail["content_truncated"] = .bool(content.next != .null)
            detail["quote_truncated"] = .bool(quote.next != .null)
            return try result(.object(detail))
        case "submit_note_draft":
            let paper = try resolveCurrentPaper(id: arguments["paper_id"].stringValue)
            let content = try required("content", arguments, maximum: 100_000)
            let key = try required("idempotency_key", arguments, maximum: 256)
            let explicitSnapshotID = try optional("snapshot_id", arguments, maximum: 512)
            let linkedDiscussionID = try optional("linked_discussion_id", arguments, maximum: 512)
            let fingerprint = try writeFingerprint([
                "document_hash": .string(paper.fileHash), "content": .string(content),
                "snapshot_id": explicitSnapshotID.map(JSONValue.string) ?? .null,
                "linked_discussion_id": linkedDiscussionID.map(JSONValue.string) ?? .null,
                "source_context_ids": arguments["source_context_ids"], "context_ids": arguments["context_ids"]
            ])
            let (saved, snapshotID) = try model.store.saveOrReplayExternalNote(
                tool: method, paperID: paper.id, idempotencyKey: key, fingerprint: fingerprint
            ) {
                var sourceIDs = try stringArray("source_context_ids", arguments, maximum: 256, required: false)
                if sourceIDs.isEmpty {
                    sourceIDs = try stringArray("context_ids", arguments, maximum: 256, required: false)
                }

                var linkedRecord: DiscussionRecord?
                if let linkedDiscussionID {
                    guard let record = try discussionRecords(for: paper).first(where: { $0.id == linkedDiscussionID || $0.messages.contains(where: { $0.id == linkedDiscussionID }) }) else {
                        throw PaperDeskError.missing("找不到要关联的讨论，或该讨论尚未共享")
                    }
                    linkedRecord = record
                    if sourceIDs.isEmpty { sourceIDs = record.sourceContextIDs }
                }
                sourceIDs = sourceIDs.reduce(into: [String]()) { result, id in
                    if !result.contains(id) { result.append(id) }
                }

                var snapshotValue: ReadingQuestionSnapshot?
                var snapshotID = explicitSnapshotID
                if let linkedSnapshot = linkedRecord?.snapshotID {
                    if let explicitSnapshotID, explicitSnapshotID != linkedSnapshot {
                        throw PaperDeskError.conflict("笔记关联的讨论与 snapshot_id 不一致")
                    }
                    snapshotID = explicitSnapshotID ?? linkedSnapshot
                }
                if let snapshotID {
                    guard let snapshot = try model.store.readingSnapshot(id: snapshotID),
                          snapshot.state.paperID == paper.id,
                          snapshot.state.documentHash == paper.fileHash else {
                        throw PaperDeskError.conflict("阅读快照不属于当前文献版本")
                    }
                    snapshotValue = snapshot
                    // A linked discussion with no source contexts intentionally
                    // remains page-anchored; do not silently turn it into a note
                    // for every selection in the snapshot.
                    if sourceIDs.isEmpty && linkedRecord == nil { sourceIDs = snapshot.state.selections.map(\.id) }
                    let allowed = Set(snapshot.state.selections.map(\.id))
                    guard Set(sourceIDs).isSubset(of: allowed) else {
                        throw PaperDeskError.conflict("笔记引用了不属于这份阅读快照的选区")
                    }
                }

                let contexts = try sourceIDs.map { contextID -> ContextSnapshot in
                    guard let context = try model.store.context(id: contextID),
                          context.paperID == paper.id,
                          context.documentHash == paper.fileHash else {
                        throw PaperDeskError.conflict("笔记引用了不属于当前文献版本的选区")
                    }
                    return context
                }
                let pageIndex: Int
                let pageLabel: String
                let quote: String
                if let first = contexts.first {
                    pageIndex = first.pageIndex
                    pageLabel = first.pageLabel
                    quote = String(first.text.prefix(4_000))
                } else {
                    let fallbackPage: Int
                    if let snapshotPage = snapshotValue?.state.pageIndex {
                        fallbackPage = snapshotPage
                    } else {
                        fallbackPage = try model.store.readingState(paperID: paper.id).pageIndex
                    }
                    let anchor = try pageAnchor(for: paper, pageIndex: fallbackPage)
                    pageIndex = anchor.index
                    pageLabel = anchor.label
                    quote = ""
                }
                let note = ReadingNote(paperID: paper.id,
                                       contextID: contexts.first?.id,
                                       pageIndex: pageIndex,
                                       pageLabel: pageLabel,
                                       quote: quote,
                                       content: content,
                                       source: "ai",
                                       status: "draft",
                                       origin: clientOrigin,
                                       kind: "note",
                                       discussionID: linkedDiscussionID)
                let saved = try model.store.insertAnchoredNote(note, contextIDs: sourceIDs, idempotencyKey: key)
                return (saved, snapshotID)
            }
            let sourceIDs = try model.store.noteContextIDs(noteID: saved.id)
            if model.selectedPaper?.id == paper.id { model.refreshNotes() }
            model.synchronizeProjectFiles(paperID: paper.id)
            return try result(.object([
                "saved": .bool(true),
                "note": try noteObject(saved, paper: paper),
                "note_id": .string(saved.id),
                "paper_id": .string(paper.id),
                "source_context_ids": .array(sourceIDs.map(JSONValue.string)),
                "snapshot_id": snapshotID.map(JSONValue.string) ?? .null,
                "linked_discussion_id": linkedDiscussionID.map(JSONValue.string) ?? .null,
                "status": .string(saved.status),
                "draft": .bool(saved.status == "draft")
            ]))
        case "search_library":
            let query = try required("query", arguments)
            let all = try model.store.papers()
            let papers = all.filter { paper in
                (boundPaperID == nil || paper.id == boundPaperID) && (paper.title.localizedCaseInsensitiveContains(query) || paper.tags.contains(where: { $0.localizedCaseInsensitiveContains(query) }))
            }
            return try result(.object(["papers": .array(papers.prefix(50).map(paperInfo)), "truncated": .bool(papers.count > 50)]))
        case "navigate_to_source":
            let context = try snapshot(id: required("context_id", arguments))
            model.showSelection(context)
            return try result(.object(["navigated": .bool(true), "paper_id": .string(context.paperID), "context_id": .string(context.id), "page_index": .number(Double(context.pageIndex))]))
        case "validate_write":
            return try validateWrite(arguments)
        case "extractive_candidates":
            let paper = try resolvePaper(id: arguments["paper_id"].stringValue)
            guard let values = arguments["page_indices"].arrayValue, !values.isEmpty, values.count <= 10,
                  values.allSatisfy({ $0.intValue != nil }) else { throw PaperDeskError.invalid("请指定一至十个整数页码索引") }
            let cursor = arguments["cursor"].intValue ?? 0
            guard cursor >= 0 else { throw PaperDeskError.invalid("cursor 无效") }
            let pages = try pdfPages(paper: paper, indices: values.compactMap(\.intValue))
            let candidates = pages.flatMap { page in ExtractiveSummary.candidates(pageIndex: page.index, pageLabel: page.label, text: page.text) }
            let pageSlice = Array(candidates.dropFirst(cursor).prefix(100))
            let next: JSONValue = cursor + pageSlice.count < candidates.count ? .number(Double(cursor + pageSlice.count)) : .null
            return try result(.object(["paper_id": .string(paper.id), "document_hash": .string(paper.fileHash), "candidates": .array(pageSlice.map { .object(["id": .string($0.id), "page_index": .number(Double($0.pageIndex)), "page_label": .string($0.pageLabel), "text": .string($0.text)]) }), "next_cursor": next, "truncated": .bool(next != .null)]))
        case "save_extractive_summary":
            let paper = try resolvePaper(id: required("paper_id", arguments))
            let hash = try required("document_hash", arguments)
            guard hash == paper.fileHash else { throw PaperDeskError.conflict("PDF 版本已变化，请重新读取原文") }
            let ids = try stringArray("candidate_ids", arguments, maximum: 100)
            let key = try required("idempotency_key", arguments, maximum: 256)
            let fingerprint = try writeFingerprint([
                "document_hash": .string(hash), "candidate_ids": .array(ids.map(JSONValue.string))
            ])
            let (note, _) = try model.store.saveOrReplayExternalNote(
                tool: method, paperID: paper.id, idempotencyKey: key, fingerprint: fingerprint
            ) {
                var pageIndices = Set<Int>()
                for id in ids {
                    guard let page = pageFromCandidateID(id) else { throw PaperDeskError.invalid("原文编号无效：\(id)") }
                    pageIndices.insert(page)
                }
                let candidates = try pdfPages(paper: paper, indices: pageIndices.sorted()).flatMap { page in ExtractiveSummary.candidates(pageIndex: page.index, pageLabel: page.label, text: page.text) }
                let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
                guard Set(ids).count == ids.count, ids.allSatisfy({ byID[$0] != nil }) else { throw PaperDeskError.conflict("原文编号不存在或重复，请重新读取候选句") }
                let sources = ids.compactMap { byID[$0] }
                let coverage = try extractionCoverage(paper: paper)
                let note = try model.store.recordExtractiveSummary(paperID: paper.id, documentHash: hash, sources: sources, coverage: coverage,
                                                                   origin: clientOrigin, status: "draft")
                return (note, nil)
            }
            let sources = try model.store.extractiveSummary(noteID: note.id)
            let pageIndices = Set(sources.map(\.pageIndex))
            if model.selectedPaper?.id == paper.id { model.refreshNotes() }
            model.synchronizeProjectFiles(paperID: paper.id)
            return try result(.object(["saved": .bool(true), "note_id": .string(note.id), "paper_id": .string(paper.id),
                                       "source_count": .number(Double(sources.count)),
                                       "pages": .array(pageIndices.sorted().map { .number(Double($0)) }),
                                       "idempotency_key": .string(key), "status": .string(note.status),
                                       "kind": .string(note.kind ?? "excerpt")]))
        default:
            throw PaperDeskError.invalid("不支持的阅读操作")
        }
    }

    /// Only prose can display links. Formula delimiters and nonnumeric double
    /// brackets may be part of the author's notation.
    private func citationLabels(in answer: String) -> Set<String> {
        Set(citationLabelOrder(in: answer))
    }

    private func citationLabelOrder(in answer: String) -> [String] {
        var labels: [String] = []
        var seen = Set<String>()
        for block in LatexDocument.blocks(answer) {
            guard case .inline(let parts) = block else { continue }
            for part in parts {
                guard case .text(let text) = part else { continue }
                var rest = text[...]
                while let open = rest.firstIndex(of: "⟦"), let close = rest[open...].firstIndex(of: "⟧") {
                    let label = rest[rest.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
                    if !label.isEmpty, label.utf8.allSatisfy({ (48...57).contains($0) }), seen.insert(label).inserted {
                        labels.append(label)
                    }
                    rest = rest[rest.index(after: close)...]
                }
            }
        }
        return labels
    }

    private func renumberCitationMarkers(in answer: String, using labels: [String: String]) -> String {
        guard let expression = try? NSRegularExpression(pattern: #"⟦\s*(\d+)\s*⟧"#) else { return answer }
        let ns = answer as NSString
        let output = NSMutableString(string: answer)
        let matches = expression.matches(in: answer, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            guard match.numberOfRanges > 1 else { continue }
            let oldLabel = ns.substring(with: match.range(at: 1))
            guard let newLabel = labels[oldLabel], oldLabel != newLabel else { continue }
            output.replaceCharacters(in: match.range, with: "⟦\(newLabel)⟧")
        }
        return output as String
    }

    /// An external client may finish successfully without calling save_discussion.
    /// Preserve its reply and any numbered sources actually created for this
    /// turn. Apply the same verified reference rendering as save_discussion.
    func archiveQuestionFallback(_ request: PendingPaperQuestion, answer: String) throws {
        let archived = try archiveAnswerFallback(
            snapshot: request.snapshot, question: request.question, answer: answer,
            archiveKey: request.archiveKey, origin: RecordOrigin(clientName: request.displayName),
            conversationID: request.conversationID)
        _ = goalDraftForArchivedRequest(snapshot: request.snapshot, question: request.question, archived: archived)
    }

    func archiveAnswerFallback(snapshot: ReadingQuestionSnapshot, question: String, answer: String,
                               archiveKey: String, origin: RecordOrigin, conversationID: String) throws -> PaperChatMessage {
        try Self.requireDiscussionAnswer(answer)
        let archived = try model.store.withCitationWrite {
            let labels = citationLabelOrder(in: answer)
            let rows = try model.store.snapshotCitations(snapshotID: snapshot.id)
            let optedOut = referenceRenderingOptedOut(question)
            let citations = model.allowsAICitationMarks && !optedOut ? rows
                .filter { labels.contains(String($0.number)) }
                .map { MessageCitation(contextID: $0.context.id, label: String($0.number), pageLabel: $0.context.pageLabel) } : []
            let paper = try model.store.paper(id: snapshot.state.paperID)
            let rendered = renderReferences(in: answer, question: question, snapshot: snapshot,
                                            paper: paper, citations: citations)
            let references = try model.store.references(paperID: paper.id)
            var warnings = rendered.warnings
            let unmatched = labels.filter { label in !citations.contains(where: { $0.label == label }) }
            if !unmatched.isEmpty {
                warnings.append("这些原文标记没有找到对应位置，已保留为普通文字：\(unmatched.map { "⟦\($0)⟧" }.joined(separator: ", "))。")
            }
            let unresolvedLabels = optedOut ? [] : PaperReferenceMentions.unresolvedLabels(in: rendered.text, references: references)
            if !unresolvedLabels.isEmpty {
                warnings.append("参考文献编号 \(unresolvedLabels.map { "[\($0)]" }.joined(separator: ", ")) 未能唯一对应到已识别的目录条目，请核对。")
            }
            return try model.store.appendDiscussion(
                paperID: paper.id, snapshotID: snapshot.id, question: question, answer: rendered.text, sourceContextIDs: [],
                idempotencyKey: archiveKey, citations: rendered.citations, origin: origin, sharedWithAI: true,
                conversationID: conversationID,
                referencedWorks: optedOut ? [] : PaperReferenceMentions.snapshots(in: rendered.text, references: references),
                citationWarnings: Array(warnings.prefix(20)), notifyReader: true)
        }
        model.refreshUnreadWrites()
        return archived
    }

    /// A deterministic fallback for a harness that emits a literal quotation
    /// but skips its reference pass. Preserve the answer's actual wording.
    private func renderReferences(in answer: String, question: String, snapshot: ReadingQuestionSnapshot,
                                  paper: Paper, citations: [MessageCitation], enabled: Bool = true)
        -> (text: String, citations: [MessageCitation], warnings: [String]) {
        guard enabled, !referenceRenderingOptedOut(question) else { return (answer, citations, []) }

        let pattern = #"“([^”\n]{12,400})”|「([^」\n]{12,400})」|"([^"\n]{12,400})"|\b10\.\d{4,9}/[A-Z0-9._/-]*[A-Z0-9]"#
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return (answer, citations, [])
        }
        var output = answer
        var resolved = citations
        var usedLabels = citationLabels(in: answer).union(citations.map(\.label))
        var nextLabel = 1
        var warnings: [String] = []
        var edits: [(Range<String.Index>, String)] = []
        var inspected = 0
        var fenced = false
        let scope = model.scope(forPaperID: paper.id)
        var document: PDFDocument?
        var pageTexts: [Int: String] = [:]
        for line in answer.split(separator: "\n", omittingEmptySubsequences: false) {
            if inspected == 32 {
                warnings.append("自動核對已達 32 处上限，请再检查其余原文引文。")
                break
            }
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") ||
                line.trimmingCharacters(in: .whitespaces).hasPrefix("~~~") {
                fenced.toggle()
                continue
            }
            guard !fenced,
                  !line.hasPrefix("    "), !line.hasPrefix("\t") else { continue }
            let text = String(line)
            let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
            let protectedRanges = referenceBackfillProtectedRanges(in: text)
            for match in matches.prefix(32) {
                guard inspected < 32, let range = Range(match.range, in: line) else { break }
                inspected += 1
                guard !protectedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
                let quoteRange = (1...3).compactMap { Range(match.range(at: $0), in: line) }.first
                guard let quoteRange else {
                    let preceding = line[..<range.lowerBound]
                    let token = preceding.split(whereSeparator: \.isWhitespace).last ?? ""
                    let trailing = line[range.upperBound...]
                    guard !token.contains("://"), !token.contains("/"),
                          trailing.first.map({ !"()[]:/".contains($0) }) ?? true else { continue }
                    let doi = String(line[range])
                    edits.append((range, "[\(doi)](https://doi.org/\(doi))"))
                    continue
                }
                guard !line[range.upperBound...].trimmingCharacters(in: .whitespaces).hasPrefix("⟦") else { continue }
                guard model.allowsAICitationMarks else {
                    warnings.append("检测到带引号的原文，但当前权限无法建立 PDF 跳转标记。")
                    continue
                }
                guard resolved.count < 32 else {
                    warnings.append("原文标记已达到 32 处上限，仍有带引号的句子未定位。")
                    continue
                }
                guard paper.fileHash == snapshot.state.documentHash else {
                    warnings.append("PDF 版本已变化，无法确认带引号原文的位置。")
                    continue
                }
                let quote = String(line[quoteRange])
                var arguments: [String: JSONValue] = ["snapshot_id": .string(snapshot.id)]
                let choices = snapshot.state.selections.filter { $0.context.sourceText == quote }
                if choices.count == 1, let selection = choices.first {
                    arguments["selection_context_id"] = .string(selection.id)
                } else {
                    guard scope == .page || (scope == .document && paper.pageCount <= 250) else {
                        warnings.append("一处带引号原文超出当前共享范围，未添加跳转标记。")
                        continue
                    }
                    if document == nil { document = try? pdfDocument(for: paper) }
                    guard let document else {
                        warnings.append("无法读取 PDF 来定位一处带引号原文。")
                        continue
                    }
                    let indices = scope == .page ? [snapshot.state.pageIndex] : Array(0..<document.pageCount)
                    var matchingPage: Int?
                    for index in indices {
                        if pageTexts[index] == nil { pageTexts[index] = document.page(at: index)?.string ?? "" }
                        guard pageTexts[index]?.range(of: quote, options: .literal) != nil else { continue }
                        if matchingPage != nil { matchingPage = nil; break }
                        matchingPage = index
                    }
                    guard let matchingPage else {
                        warnings.append("一处带引号原文未能在共享页面中唯一定位。")
                        continue
                    }
                    arguments["page_index"] = .number(Double(matchingPage))
                    arguments["quote"] = .string(quote)
                }
                guard let result = try? citePassage(.object(arguments))["structuredContent"],
                      let id = result["citation_id"].stringValue else {
                    warnings.append("一处带引号原文未能建立 PDF 跳转标记，请核对页码。")
                    continue
                }
                let label: String
                if let existing = resolved.first(where: { $0.contextID == id }) {
                    label = existing.label
                } else {
                    while usedLabels.contains(String(nextLabel)) { nextLabel += 1 }
                    label = String(nextLabel)
                    usedLabels.insert(label)
                    resolved.append(MessageCitation(contextID: id, label: label, pageLabel: result["page_label"].stringValue))
                }
                edits.append((range.upperBound..<range.upperBound, "⟦\(label)⟧"))
            }
        }
        for (range, replacement) in edits.reversed() { output.replaceSubrange(range, with: replacement) }
        return (output, resolved.sorted { (Int($0.label) ?? .max) < (Int($1.label) ?? .max) }, warnings)
    }

    private func referenceRenderingOptedOut(_ question: String) -> Bool {
        let request = question.lowercased()
        let optOut = ["不加引用", "不添加引用", "不要引用", "不需要引用", "不要标", "不做标注", "不需要标注",
                      "no citations", "without citations", "do not cite", "no highlights", "don't cite"]
        return optOut.contains(where: { request.contains($0) })
    }

    private func referenceBackfillProtectedRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let patterns = [#"`+[^`]*`+"#, #"(?<!\\)\$[^$\n]+\$"#, #"\\\([^\n]*?\\\)"#,
                        #"\[[^\]\n]+\]\([^)]+\)"#]
        return patterns.flatMap { pattern in
            (try? NSRegularExpression(pattern: pattern))?.matches(in: text, range: fullRange).map(\.range) ?? []
        }
    }

    private func discussionFeedback(_ value: JSONValue) throws -> (kind: ReadingFeedbackKind, evidence: String)? {
        guard value != .null else { return nil }
        guard let fields = value.objectValue, fields.count == 2,
              let rawKind = fields["kind"]?.stringValue, let kind = ReadingFeedbackKind(rawValue: rawKind) else {
            throw PaperDeskError.invalid("feedback 必须包含有效的 kind 和 evidence")
        }
        return (kind, try required("evidence", value, maximum: 240))
    }

    private func optionalReferenceText(_ value: JSONValue?) -> String? {
        guard let raw = value?.stringValue else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 2_000 || trimmed == "null" { return nil }
        return trimmed
    }

    private func referenceObject(_ reference: PaperReference, rawLimit: Int) -> JSONValue {
        let raw = String(reference.rawText.prefix(rawLimit))
        return .object([
            "reference_id": .string(reference.id),
            "paper_id": .string(reference.paperID),
            "label": .string(reference.displayLabel),
            "entry_index": .number(Double(reference.entryIndex)),
            "authors": reference.authors.map(JSONValue.string) ?? .null,
            "first_author": reference.firstAuthor.map(JSONValue.string) ?? .null,
            "title": reference.title.map(JSONValue.string) ?? .null,
            "year": reference.year.map { .number(Double($0)) } ?? .null,
            "venue": reference.venue.map(JSONValue.string) ?? .null,
            "doi": reference.doi.map(JSONValue.string) ?? .null,
            "arxiv_id": reference.arxivID.map(JSONValue.string) ?? .null,
            "url": reference.url.map(JSONValue.string) ?? .null,
            "status": .string(reference.status.rawValue),
            "source": .string(reference.source.rawValue),
            "page_index": .number(Double(reference.pageIndex)),
            "page_label": .string(reference.pageLabel),
            "verified_at": reference.verifiedAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "verified_by": reference.verifiedBy.map(JSONValue.string) ?? .null,
            "evidence_url": reference.evidenceURL.map(JSONValue.string) ?? .null,
            "raw_text": .string(raw),
            "raw_truncated": .bool(raw.count < reference.rawText.count)
        ])
    }

    private func saveDiscussion(_ arguments: JSONValue) throws -> (PaperChatMessage, [String: JSONValue], Bool) {
        let explicitSnapshotID = try optional("snapshot_id", arguments, maximum: 512)
        guard let snapshotID = explicitSnapshotID ?? pendingQuestion?.snapshot.id else {
            throw PaperDeskError.invalid("请先获取本轮阅读状态，再用返回的 snapshot_id 和本轮问题保存回答。")
        }
        if let pendingQuestion, pendingQuestion.snapshot.id != snapshotID {
            throw PaperDeskError.conflict("请使用发送时固定的阅读快照来保存回答。")
        }
        guard let snapshot = try model.store.readingSnapshot(id: snapshotID) else { throw PaperDeskError.missing("找不到这份阅读状态快照") }
        let paper = try resolvePaper(id: snapshot.state.paperID)
        guard snapshot.state.documentHash == paper.fileHash else {
            throw PaperDeskError.conflict("讨论所用的阅读状态不属于当前文献版本")
        }
        let projectTurn = pendingQuestion == nil ? snapshot.externalTurn : nil
        if let projectTurn {
            let client = clientOrigin?.clientName.flatMap { QuestionClientRegistry.adapter(clientName: $0)?.id }
            guard client == projectTurn.client else {
                throw PaperDeskError.conflict("这份阅读快照不属于当前客户端。")
            }
            if try model.store.externalReadingTurnIsComplete(projectTurn.archiveKey),
               try model.store.archivedDiscussion(paperID: paper.id, idempotencyKey: projectTurn.archiveKey) == nil {
                throw PaperDeskError.conflict("这次外部阅读已结束，请重新获取阅读状态。")
            }
            if let providedQuestion = try optional("question", arguments, maximum: 20_000),
               providedQuestion.trimmingCharacters(in: .whitespacesAndNewlines) != projectTurn.question {
                throw PaperDeskError.conflict("提交的问题与本轮阅读快照中的问题不同。")
            }
        }
        let question = try pendingQuestion?.question ?? projectTurn?.question ?? required("question", arguments, maximum: 20_000)
        let submittedAnswer = try required("answer", arguments, maximum: 100_000)
        try Self.requireDiscussionAnswer(submittedAnswer)
        var answer = submittedAnswer
        let key: String
        if let archivedKey = pendingQuestion?.archiveKey ?? projectTurn?.archiveKey {
            key = archivedKey
        } else if let providedKey = try optional("idempotency_key", arguments, maximum: 256) {
            key = providedKey
        } else {
            key = Self.derivedArchiveKey(snapshotID: snapshotID, question: question)
        }
        let requestFields = ["source_context_ids", "citations", "citation_anchors", "citation_warnings",
                             "render_references", "feedback", "answer_mode", "previous_discussion_id", "goal_suggestion"]
        var request: [String: JSONValue] = ["snapshot_id": .string(snapshotID), "question": .string(question),
                                            "answer": .string(submittedAnswer)]
        for field in requestFields where arguments[field] != .null {
            if arguments[field].arrayValue?.isEmpty == true || (field == "render_references" && arguments[field] == .bool(true)) {
                continue
            }
            if pendingQuestion != nil, field == "previous_discussion_id" { continue }
            request[field] = arguments[field]
        }
        let fingerprint = try writeFingerprint(request)
        if let archived = try model.store.replayArchivedDiscussion(paperID: paper.id, idempotencyKey: key,
                                                                   requestFingerprint: fingerprint) {
            return (archived, discussionSaveFields(archived, paperID: paper.id, snapshotID: snapshotID,
                                                   submittedAnswer: submittedAnswer), false)
        }
        let sourceIDs = try stringArray("source_context_ids", arguments, maximum: 32, required: false)
        var citationWarnings = try citationWarningArray(arguments["citation_warnings"])
        var citationValues: [JSONValue] = []
        for field in ["citation_anchors", "citations"] where arguments[field] != .null {
            guard let values = arguments[field].arrayValue else {
                throw PaperDeskError.invalid("缺少或无效的参数：\(field)")
            }
            citationValues += values
        }
        if !citationValues.isEmpty, !model.allowsAICitationMarks {
            citationValues = []
            citationWarnings.append(L("PaperDesk 的「允许 AI 标记 PDF 原文」已关闭，本轮引用已忽略并保留文字出处。",
                                      "PDF citation marks are disabled; citations were ignored. Keep the plain-text source."))
        }
        let allowed = Set(snapshot.state.selections.map(\.id))
        guard Set(sourceIDs).isSubset(of: allowed) else { throw PaperDeskError.conflict("讨论引用了不属于这次阅读状态的选区") }
        let submittedCitations = try resolvedCitations(citationValues, snapshotID: snapshotID, maximum: 32)
        let numbered = Dictionary(uniqueKeysWithValues: try model.store.snapshotCitations(snapshotID: snapshotID)
            .map { ($0.context.id, $0) })
        let occurrenceOrder = citationLabelOrder(in: answer)
        let markers = Set(occurrenceOrder)
        let submittedLabels = Set(submittedCitations.map { $0.citation.label })
        var candidates: [String: Set<String>] = [:]
        var invalidLabels = Set<String>()
        for (citation, isAnchor) in submittedCitations {
            guard let row = numbered[citation.contextID] else {
                invalidLabels.insert(citation.label)
                citationWarnings.append("有一处提交的原文不属于本轮阅读快照，对应标记将保留为普通文字。")
                continue
            }
            let storedLabel = String(row.number)
            if !isAnchor, citation.label != storedLabel {
                citationWarnings.append("原文编号 \(citation.label) 与阅读器返回的编号不一致，已按阅读器记录校正。")
                // Older callers may write the registered number in the answer
                // even when their citation object's label differs.
                if !markers.contains(citation.label), !submittedLabels.contains(storedLabel) {
                    candidates[storedLabel, default: []].insert(citation.contextID)
                }
            }
            candidates[citation.label, default: []].insert(citation.contextID)
        }
        let matched = occurrenceOrder.compactMap { label -> (String, SnapshotCitation)? in
            guard !invalidLabels.contains(label), let ids = candidates[label], ids.count == 1,
                  let id = ids.first, let row = numbered[id] else { return nil }
            return (label, row)
        }
        let missingLabels = markers.subtracting(matched.map { $0.0 })
        if !missingLabels.isEmpty {
            let labels = occurrenceOrder.filter { missingLabels.contains($0) }
                .map { "⟦\($0)⟧" }.joined(separator: ", ")
            citationWarnings.append("这些原文标记没有找到对应位置，已保留为普通文字：\(labels)。")
        }
        if !Set(submittedCitations.map { $0.citation.contextID }).isSubset(of: Set(matched.map { $0.1.context.id })) {
            citationWarnings.append("有原文位置未在回答正文标出，已省略未使用的定位。")
        }
        var displayLabels: [String: String] = [:]
        var contextLabels: [String: String] = [:]
        var citations: [MessageCitation] = []
        for (original, row) in matched {
            if let existing = contextLabels[row.context.id] {
                displayLabels[original] = existing
                continue
            }
            let label = missingLabels.isEmpty ? String(citations.count + 1) : original
            displayLabels[original] = label
            contextLabels[row.context.id] = label
            citations.append(MessageCitation(contextID: row.context.id, label: label, pageLabel: row.context.pageLabel))
        }
        if displayLabels.contains(where: { $0.key != $0.value }) {
            answer = renumberCitationMarkers(in: answer, using: displayLabels)
            citationWarnings.append("原文编号已按正文首次出现顺序整理，请再核对每个标记是否贴近正确说法。")
        }
        let optedOut = referenceRenderingOptedOut(question) || arguments["render_references"].boolValue == false
        let rendered = renderReferences(in: answer, question: question, snapshot: snapshot, paper: paper,
                                        citations: citations, enabled: !optedOut)
        citations = rendered.citations
        citationWarnings.append(contentsOf: rendered.warnings)
        let references = try model.store.references(paperID: paper.id)
        let referencedWorks = optedOut ? [] : PaperReferenceMentions.snapshots(in: rendered.text, references: references)
        let unresolvedLabels = optedOut ? [] : PaperReferenceMentions.unresolvedLabels(in: rendered.text, references: references)
        if !unresolvedLabels.isEmpty {
            citationWarnings.append("参考文献编号 \(unresolvedLabels.map { "[\($0)]" }.joined(separator: ", ")) 未能唯一对应到已识别的目录条目，请核对。")
        }
        let cleanedWarnings = citationWarnings.map {
            String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        }.filter { !$0.isEmpty }
        var uniqueWarnings: [String] = []
        for warning in cleanedWarnings where !uniqueWarnings.contains(warning) {
            uniqueWarnings.append(warning)
        }
        citationWarnings = Array(uniqueWarnings.prefix(20))
        let feedback = try discussionFeedback(arguments["feedback"])
        let mode: ReadingAnswerMode?
        if let rawMode = try optional("answer_mode", arguments) {
            guard let parsedMode = ReadingAnswerMode(rawValue: rawMode) else {
                throw PaperDeskError.invalid("answer_mode 无效")
            }
            mode = parsedMode
        } else {
            mode = nil
        }
        let previous = if let pendingQuestion {
            feedback == nil ? nil : pendingQuestion.previousAnswerID
        } else {
            try optional("previous_discussion_id", arguments)
        }
        guard feedback == nil || previous != nil else {
            throw PaperDeskError.invalid("记录反馈时需要同一对话的上一条已归档回答")
        }
        let archived = try model.store.appendDiscussion(paperID: paper.id, snapshotID: snapshotID, question: question, answer: rendered.text, sourceContextIDs: sourceIDs, idempotencyKey: key, citations: citations,
                                                        origin: clientOrigin, manuallyRecorded: false, sharedWithAI: true,
                                                        conversationID: pendingQuestion?.conversationID
                                                            ?? projectTurn?.conversationID ?? clientConversationID,
                                                        continuingFrom: previous, feedbackKind: feedback?.kind,
                                                        feedbackEvidence: feedback?.evidence,
                                                        referencedWorks: referencedWorks,
                                                        citationWarnings: citationWarnings,
                                                        answerMode: mode,
                                                            goalSuggestion: discussionGoalSuggestion(arguments["goal_suggestion"],
                                                                                                     question: question, parent: snapshot.goalSuggestionParent),
                                                            requestFingerprint: fingerprint, notifyReader: true)
        return (archived, discussionSaveFields(archived, paperID: paper.id, snapshotID: snapshotID,
                                               submittedAnswer: submittedAnswer), true)
    }

    private func discussionSaveFields(_ archived: PaperChatMessage, paperID: String, snapshotID: String,
                                      submittedAnswer: String) -> [String: JSONValue] {
        [
            "saved": .bool(true), "message_id": .string(archived.id), "paper_id": .string(paperID),
            "snapshot_id": .string(snapshotID),
            "source_context_ids": .array((archived.sourceContextIDs ?? []).map(JSONValue.string)),
            "citation_context_ids": .array((archived.citations ?? []).map { .string($0.contextID) }),
            "rendered_answer": archived.text == submittedAnswer ? .null : .string(archived.text),
            "citation_warnings": .array((archived.citationWarnings ?? []).map(JSONValue.string)),
            "conversation_id": archived.conversationID.map(JSONValue.string) ?? .null,
            "goal_suggestion_saved": .bool(archived.goalSuggestion != nil),
            "origin": originObject(archived.origin)
        ]
    }

    private func discussionReceipt(for archived: PaperChatMessage, goalDraft: JSONValue) -> String {
        var actions = [L("答复已写入", "Reply saved")]
        if let count = archived.citations?.count, count > 0 {
            let english = count == 1 ? "1 source mark saved" : "\(count) source marks saved"
            actions.append(L("已标注原文 \(count) 处", english))
        }
        if let count = archived.citationWarnings?.count, count > 0 {
            let english = count == 1 ? "1 citation notice in the reading record" : "\(count) citation notices in the reading record"
            actions.append(L("有 \(count) 条引用提示，见阅读记录", english))
        }
        switch goalDraft["status"].stringValue {
        case "pending":
            actions.append(goalDraft["kind"].stringValue == "subgoal"
                ? L("子目标草案待确认", "Subgoal draft awaiting confirmation")
                : L("主目标草案待确认", "Main goal draft awaiting confirmation"))
        case "needs_parent":
            actions.append(L("提交子目标需先选择上级目标", "Select a parent goal to submit the subgoal"))
        case "failed":
            actions.append(L("目标草案写入失败", "Goal draft could not be saved"))
        default:
            if archived.goalSuggestion != nil {
                actions.append(L("已附子目标建议", "Subgoal suggestion attached"))
            }
        }
        let prefix = L(MCPProtocol.discussionReceiptPrefixChinese, MCPProtocol.discussionReceiptPrefixEnglish)
        return prefix + " " + actions.joined(separator: " · ")
    }

    static func isDiscussionReceipt(_ text: String) -> Bool {
        let start = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "*_`"))
        return start.hasPrefix(MCPProtocol.discussionReceiptPrefixChinese)
            || start.hasPrefix(MCPProtocol.discussionReceiptPrefixEnglish)
    }

    private static func requireDiscussionAnswer(_ text: String) throws {
        guard !isDiscussionReceipt(text) else {
            throw PaperDeskError.invalid(L("本轮缺少可归档的答复正文，请提交完整答复。",
                                           "The full answer is missing. Submit it to save_discussion to finish archiving."))
        }
    }

    private func writeFingerprint(_ request: [String: JSONValue]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data: try encoder.encode(request)).map { String(format: "%02x", $0) }.joined()
    }

    private static func derivedArchiveKey(snapshotID: String, question: String) -> String {
        let digest = SHA256.hash(data: Data((snapshotID + "\u{0}" + question).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "auto-" + digest
    }

    private func resolvedCitations(_ values: [JSONValue], snapshotID: String,
                                   maximum: Int) throws -> [(citation: MessageCitation, isAnchor: Bool)] {
        guard values.count <= maximum else {
            throw PaperDeskError.invalid("citations 参数无效或超过上限")
        }
        return try values.enumerated().map { offset, item in
            if let contextID = item["context_id"].stringValue {
                guard let label = item["label"].stringValue,
                      !contextID.isEmpty, contextID.count <= 512,
                      !label.isEmpty, label.count <= 16 else {
                    throw PaperDeskError.invalid("citations 含有无效项目")
                }
                return (MessageCitation(contextID: contextID, label: label), false)
            }
            let provisional = try optional("label", item, maximum: 16) ?? String(offset + 1)
            var anchor = item.objectValue ?? [:]
            anchor["snapshot_id"] = .string(snapshotID)
            let structured: JSONValue
            do {
                structured = try citePassage(.object(anchor))["structuredContent"]
            } catch let error as PaperDeskError {
                // The batch is atomic. Identify the bad locator so the client
                // can correct it without probing every source separately.
                throw PaperDeskError.invalid("原文定位第 \(offset + 1) 处：\(error.localizedDescription)")
            }
            guard let contextID = structured["citation_id"].stringValue else {
                throw PaperDeskError.conflict("无法定位 citation_anchors 中的第 \(offset + 1) 处原文")
            }
            return (MessageCitation(contextID: contextID, label: provisional,
                                    pageLabel: structured["page_label"].stringValue), true)
        }
    }

    /// Schema-only dry run for a write tool. It never touches the library, so a
    /// client can fill the fixed form and check it before submitting.
    private func validateWrite(_ arguments: JSONValue) throws -> JSONValue {
        let tool = try required("tool", arguments, maximum: 128)
        guard MCPProtocol.externalWriteTools.contains(tool) else {
            throw PaperDeskError.invalid("validate_write 只接受外部写入工具：\(MCPProtocol.externalWriteTools.sorted().joined(separator: ", "))")
        }
        guard let definition = MCPProtocol.toolDefinitions.first(where: { $0["name"].stringValue == tool }),
              definition["inputSchema"] != .null else {
            throw PaperDeskError.missing("找不到工具 \(tool) 的写入表单")
        }
        let schema = definition["inputSchema"]
        let properties = schema["properties"].objectValue ?? [:]
        let requiredKeys = schema["required"].arrayValue?.compactMap(\.stringValue) ?? []
        var missing: [String] = []
        var unexpected: [String] = []
        var issues: [JSONValue] = []
        let submitted: [String: JSONValue]
        let rawSubmitted = arguments["arguments"]
        if rawSubmitted == .null {
            submitted = [:]
        } else if let object = rawSubmitted.objectValue {
            submitted = object
        } else {
            submitted = [:]
            issues.append(.object(["field": .string("arguments"), "reason": .string("必须是对象")]))
        }
        for name in requiredKeys where submitted[name] == nil || submitted[name] == .null {
            missing.append(name)
        }
        for (name, value) in submitted.sorted(by: { $0.key < $1.key }) where !name.hasPrefix("_") {
            guard let property = properties[name] else {
                unexpected.append(name)
                continue
            }
            // Optional JSON properties use null as an omitted value in the
            // write handlers. Required nulls are already reported in missing.
            if value == .null && !requiredKeys.contains(name) { continue }
            validateSchemaValue(value, schema: property, path: name, issues: &issues)
        }

        // `oneOf`/`anyOf`/`not` live on the tool's object schema rather than
        // on an individual property. Run only those constraints here so the
        // regular property pass above does not duplicate every field issue.
        if let schemaObject = schema.objectValue {
            var constraints: [String: JSONValue] = [:]
            for key in ["oneOf", "anyOf", "not"] where schemaObject[key] != nil {
                constraints[key] = schemaObject[key]
            }
            if !constraints.isEmpty {
                validateSchemaValue(.object(submitted), schema: .object(constraints), path: "arguments", issues: &issues)
            }
        }
        return try result(.object([
            "tool": .string(tool),
            "valid": .bool(missing.isEmpty && unexpected.isEmpty && issues.isEmpty),
            "missing": .array(missing.map(JSONValue.string)),
            "unexpected": .array(unexpected.map(JSONValue.string)),
            "invalid": .array(issues)
        ]))
    }

    private func validateSchemaValue(_ value: JSONValue, schema: JSONValue, path: String,
                                     issues: inout [JSONValue]) {
        func problem(_ reason: String) {
            issues.append(.object(["field": .string(path), "reason": .string(reason)]))
        }
        func matches(_ candidate: JSONValue, _ candidateSchema: JSONValue) -> Bool {
            var candidateIssues: [JSONValue] = []
            validateSchemaValue(candidate, schema: candidateSchema, path: path, issues: &candidateIssues)
            return candidateIssues.isEmpty
        }
        func number(_ value: JSONValue) -> Double? {
            if case let .number(value) = value { return value }
            return nil
        }
        if let alternatives = schema["anyOf"].arrayValue, !alternatives.isEmpty,
           !alternatives.contains(where: { matches(value, $0) }) {
            problem("至少满足一个条件")
        }
        if let alternatives = schema["oneOf"].arrayValue, !alternatives.isEmpty,
           alternatives.filter({ matches(value, $0) }).count != 1 {
            problem("必须满足且只能满足一个条件")
        }
        let forbidden = schema["not"]
        if forbidden != .null, matches(value, forbidden) {
            problem("不符合定位方式的组合")
        }
        if let type = schema["type"].stringValue {
            switch type {
            case "string":
                guard let text = value.stringValue else { problem("必须是字符串"); return }
                if let min = schema["minLength"].intValue, text.count < min { problem("至少 \(min) 个字符") }
                if let max = schema["maxLength"].intValue, text.count > max { problem("最多 \(max) 个字符") }
                if let pattern = schema["pattern"].stringValue,
                   let regex = try? NSRegularExpression(pattern: pattern),
                   regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil {
                    problem("格式无效")
                }
                if schema["format"].stringValue == "http-url" {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && trimmed != "null" {
                        guard let url = URL(string: trimmed),
                              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                              url.host?.isEmpty == false, url.user == nil, url.password == nil else {
                            problem("必须是有效的 http(s) 地址")
                            break
                        }
                    }
                }
            case "integer":
                guard let integer = value.intValue else { problem("必须是整数"); return }
                if let min = schema["minimum"].intValue, integer < min { problem("不能小于 \(min)") }
                if let max = schema["maximum"].intValue, integer > max { problem("不能大于 \(max)") }
            case "number":
                guard let numeric = number(value), numeric.isFinite else { problem("必须是有限数字"); return }
                if let min = number(schema["minimum"]), numeric < min { problem("不能小于 \(min)") }
                if let max = number(schema["maximum"]), numeric > max { problem("不能大于 \(max)") }
            case "boolean":
                guard value.boolValue != nil else { problem("必须是布尔值"); return }
            case "array":
                guard let items = value.arrayValue else { problem("必须是数组"); return }
                if let min = schema["minItems"].intValue, items.count < min { problem("至少 \(min) 项") }
                if let max = schema["maxItems"].intValue, items.count > max { problem("最多 \(max) 项") }
                let itemSchema = schema["items"]
                if itemSchema != .null {
                    for (index, item) in items.enumerated() {
                        validateSchemaValue(item, schema: itemSchema, path: "\(path)[\(index)]", issues: &issues)
                    }
                }
            case "object":
                guard let object = value.objectValue else { problem("必须是对象"); return }
                let properties = schema["properties"].objectValue ?? [:]
                let requiredKeys = schema["required"].arrayValue?.compactMap(\.stringValue) ?? []
                for key in requiredKeys where object[key] == nil || object[key] == .null {
                    problem("缺少字段 \(key)")
                }
                for (key, child) in object.sorted(by: { $0.key < $1.key }) {
                    if let childSchema = properties[key] {
                        if child == .null && !requiredKeys.contains(key) { continue }
                        validateSchemaValue(child, schema: childSchema, path: "\(path).\(key)", issues: &issues)
                    } else if schema["additionalProperties"].boolValue == false {
                        problem("不允许字段 \(key)")
                    }
                }
            default:
                break
            }
        }
        if let allowed = schema["enum"].arrayValue, !allowed.isEmpty, !allowed.contains(value) {
            problem("必须是以下之一：\(allowed.compactMap(\.stringValue).joined(separator: ", "))")
        }
    }

    private func citationWarningArray(_ value: JSONValue?) throws -> [String] {
        guard let value, value != .null else { return [] }
        guard let values = value.arrayValue, values.count <= 20 else {
            throw PaperDeskError.invalid("citation_warnings 参数无效或超过 20 条")
        }
        var warnings: [String] = []
        for item in values {
            guard let text = item.stringValue else {
                throw PaperDeskError.invalid("citation_warnings 中的每项都必须是文字")
            }
            let warning = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !warning.isEmpty, warning.count <= 500 else {
                throw PaperDeskError.invalid("每条 citation_warnings 必须为 1 到 500 个字符")
            }
            if !warnings.contains(warning) { warnings.append(warning) }
        }
        return warnings
    }

    private func stringArray(_ key: String, _ arguments: JSONValue, maximum: Int, required: Bool = true) throws -> [String] {
        if !required, arguments[key] == .null { return [] }
        guard let values = arguments[key].arrayValue else {
            throw PaperDeskError.invalid("缺少或无效的参数：\(key)")
        }
        guard values.count <= maximum else { throw PaperDeskError.invalid("参数 \(key) 太长") }
        let strings = values.compactMap(\.stringValue)
        guard strings.count == values.count, strings.allSatisfy({ !$0.isEmpty && $0.count <= 512 }) else { throw PaperDeskError.invalid("参数 \(key) 含有无效项目") }
        return strings
    }

    private struct PDFPageText {
        var index: Int
        var label: String
        var text: String
    }

    private func pdfDocument(for paper: Paper) throws -> PDFDocument {
        let url = model.store.pdfURL(for: paper)
        guard let document = PDFDocument(url: url) else { throw PaperDeskError.missing("无法打开这篇 PDF") }
        return document
    }

    private func connectionPolicy(for paper: Paper?) -> [String: JSONValue] {
        let scope = paper.map { model.scope(forPaperID: $0.id) }
        let mode: String
        if model.allowsAICitationMarks {
            switch scope {
            case .selection: mode = "selected_passages"
            case .page: mode = "current_page"
            case .document: mode = "document"
            case nil: mode = "unavailable"
            }
        } else {
            mode = "disabled"
        }
        return [
            "connected": .bool(true),
            "paper_id": paper.map { .string($0.id) } ?? .null,
            "document_hash": paper.map { .string($0.fileHash) } ?? .null,
            "scope": scope.map { .string($0.rawValue) } ?? .null,
            "citation_marks_enabled": .bool(model.allowsAICitationMarks),
            "citation_mode": .string(mode)
        ]
    }

    private func citationPolicyError(_ code: String, _ message: String) -> JSONValue {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(message)])]),
            "structuredContent": .object(["code": .string(code), "message": .string(message)]),
            "isError": .bool(true)
        ])
    }

    private func citePassage(_ arguments: JSONValue) throws -> JSONValue {
        let snapshotID = try required("snapshot_id", arguments, maximum: 512)
        guard let snapshot = try model.store.readingSnapshot(id: snapshotID) else {
            throw PaperDeskError.missing("找不到这份阅读状态快照")
        }
        let paper = try resolvePaper(id: snapshot.state.paperID)
        let hash = try optional("document_hash", arguments)
        if let hash, hash != paper.fileHash { throw PaperDeskError.conflict("PDF 版本已变化，请重新读取文献。") }
        guard snapshot.state.documentHash == paper.fileHash else {
            throw PaperDeskError.conflict("这份阅读状态对应的 PDF 版本已经变化")
        }
        let selectionID = try optional("selection_context_id", arguments, maximum: 512)
        let quote = try optional("quote", arguments, maximum: 1_200)
        let hasRegion = arguments["region"] != .null
        if let selectionID {
            guard quote == nil, !hasRegion, arguments["page_index"] == .null else {
                throw PaperDeskError.invalid(L("按选区标注时，只需提供选区编号。", "When citing a selection, provide its context ID as the only location."))
            }
            guard let selection = snapshot.state.selections.first(where: { $0.id == selectionID }) else {
                throw PaperDeskError.conflict(L("请选择这次阅读状态里的原文选区。", "Use a selection from this reading snapshot."))
            }
            return try registerCitation(selection.context, snapshotID: snapshotID, paper: paper, reuseContext: true)
        }
        guard (quote != nil) != hasRegion else {
            throw PaperDeskError.invalid("原句和矩形坐标只能指定一种。")
        }
        guard let pageIndex = arguments["page_index"].intValue, (0..<paper.pageCount).contains(pageIndex) else {
            throw PaperDeskError.invalid("引用所在的 PDF 页码无效。")
        }
        if model.scope(forPaperID: paper.id) == .selection {
            let matches = snapshot.state.selections.filter {
                $0.context.pageIndex == pageIndex && $0.context.sourceText == quote
            }
            guard let quote, !quote.isEmpty, matches.count == 1, let selection = matches.first else {
                return citationPolicyError("selection_required",
                    L("当前只共享已选的原文。请用这次阅读状态的选区编号标注。",
                      "Only selected passages are shared. Cite a selection from this snapshot by its context ID."))
            }
            return try registerCitation(selection.context, snapshotID: snapshotID, paper: paper, reuseContext: true)
        }
        try checkPageScope(paper: paper, indices: [pageIndex], snapshotPage: snapshot.state.pageIndex)
        let document = try pdfDocument(for: paper)
        guard let page = document.page(at: pageIndex) else { throw PaperDeskError.missing("找不到引用所在的 PDF 页。") }

        let target: ContextSnapshot
        var imageRect: CGRect?
        if let quote {
            target = try Self.focusForQuote(quote, page: page, in: document, paper: paper)
        } else {
            let rect = try focusRect(arguments["region"], on: page)
            let region = PageRegion(pageIndex: pageIndex, x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
            let text = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            target = ContextSnapshot(paperID: paper.id, documentHash: paper.fileHash, pageIndex: pageIndex,
                                     pageLabel: page.label ?? String(pageIndex + 1), text: text, regions: [region])
            imageRect = rect
        }
        // Explicit reader selections were handled above. Check AI-selected
        // bounds before rendering a potentially large image or saving it.
        guard !CitationFootprint.isOversized(target.regions, on: page) else {
            throw PaperDeskError.invalid(Self.broadCitationHint)
        }
        let image = try imageRect.map { try PDFRegionRenderer.render(page: page, bounds: $0) }
        return try registerCitation(target, snapshotID: snapshotID, paper: paper, image: image)
    }

    private static var broadCitationHint: String {
        L("标注范围过大。请缩小到关键原句、单个公式或图中局部。无法精确定位时，去掉对应标记，保留页码或式号。",
          "Source area too large. Narrow it to a key sentence, one equation, or a figure detail. If that is impossible, omit the mark and keep the page or equation number in the text.")
    }

    private func registerCitation(_ target: ContextSnapshot, snapshotID: String, paper: Paper,
                                  image: Data? = nil, reuseContext: Bool = false) throws -> JSONValue {
        guard target.paperID == paper.id, target.documentHash == paper.fileHash,
              (0..<paper.pageCount).contains(target.pageIndex), !target.regions.isEmpty,
              target.regions.allSatisfy({ $0.pageIndex == target.pageIndex }) else {
            throw PaperDeskError.conflict(L("这处引用没有对应当前 PDF 的有效位置。", "The citation has no valid location in the current PDF."))
        }
        return try model.store.withCitationWrite {
            let existing = try model.store.snapshotCitations(snapshotID: snapshotID)
            // Retrying the same passage reuses its footnote instead of consuming
            // the next number.
            if let duplicate = existing.first(where: {
                $0.context.pageIndex == target.pageIndex &&
                    $0.context.regions == target.regions &&
                    $0.context.sourceText == target.sourceText
            }) {
                return try result(citationObject(duplicate, paper: paper))
            }
            guard existing.count < 32 else {
                throw PaperDeskError.invalid("每条回答最多引用 32 处原文")
            }
            let saved = reuseContext ? target : try model.store.saveContext(target, imageData: image)
            let citation = try model.store.addSnapshotCitation(snapshotID: snapshotID, contextID: saved.id, maximum: 32)
            return try result(citationObject(citation, paper: paper))
        }
    }

    private func citationObject(_ citation: SnapshotCitation, paper: Paper) -> JSONValue {
        .object([
            "citation_id": .string(citation.context.id),
            "number": .number(Double(citation.number)),
            "label": .string(String(citation.number)),
            "page_index": .number(Double(citation.context.pageIndex)),
            "page_label": .string(citation.context.pageLabel),
            "quote": .string(String(citation.context.sourceText.prefix(4_000))),
            "paper": paperInfo(paper)
        ])
    }

    static func focusForQuote(_ quote: String, page: PDFPage, in document: PDFDocument, paper: Paper) throws -> ContextSnapshot {
        guard let text = page.string as NSString? else { throw PaperDeskError.missing("该页没有可匹配的 PDF 原文。") }
        let range = text.range(of: quote, options: .literal)
        guard range.location != NSNotFound, NSMaxRange(range) <= page.numberOfCharacters else {
            throw PaperDeskError.missing("在指定页找不到这段原文。")
        }
        let remainder = NSRange(location: range.location + 1, length: text.length - range.location - 1)
        guard text.range(of: quote, options: .literal, range: remainder).location == NSNotFound else {
            throw PaperDeskError.conflict("原句在该页出现多次，请提供更完整的原文或指定矩形。")
        }
        guard let selection = page.selection(for: range), selection.string == quote,
              let context = AppModel.textSelectionContext(selection, in: document, paper: paper) else {
            throw PaperDeskError.missing("无法把这段原文精确定位到页面。")
        }
        return context
    }

    private func focusRect(_ value: JSONValue, on page: PDFPage) throws -> CGRect {
        let fields = ["x", "y", "width", "height"].compactMap { key -> Double? in
            guard case let .number(number) = value[key], number.isFinite else { return nil }
            return number
        }
        guard fields.count == 4, fields[2] >= 4, fields[3] >= 4 else {
            throw PaperDeskError.invalid("请提供能定位引用的原句或有效的页内矩形。")
        }
        let rect = CGRect(x: fields[0], y: fields[1], width: fields[2], height: fields[3])
        guard page.bounds(for: .cropBox).contains(rect) else { throw PaperDeskError.invalid("矩形超出指定的 PDF 页面范围。") }
        return rect
    }

    private func pdfPages(paper: Paper, indices: [Int]) throws -> [PDFPageText] {
        try checkPaper(paper)
        let document = try pdfDocument(for: paper)
        var result: [PDFPageText] = []
        for index in Array(Set(indices)).sorted() {
            guard index >= 0, index < document.pageCount, let page = document.page(at: index) else { throw PaperDeskError.invalid("页码超出文献范围：\(index + 1)") }
            result.append(PDFPageText(index: index, label: page.label ?? String(index + 1), text: String((page.string ?? "").prefix(40_000))))
        }
        return result
    }

    private func extractionCoverage(paper: Paper) throws -> ExtractiveCoverage {
        let document = try pdfDocument(for: paper)
        var textPages: [Int] = []
        var unavailable: [Int] = []
        for index in 0..<document.pageCount {
            let text = document.page(at: index)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty { unavailable.append(index) } else { textPages.append(index) }
        }
        return ExtractiveCoverage(textPageIndices: textPages, unavailablePageIndices: unavailable)
    }

    private func checkPageScope(paper: Paper, indices: [Int], snapshotPage: Int? = nil) throws {
        switch model.scope(forPaperID: paper.id) {
        case .selection:
            throw PaperDeskError.invalid("当前范围为“仅选区”，请使用阅读状态快照或固定选区")
        case .page:
            let pageIndex = try snapshotPage ?? pendingQuestion?.snapshot.state.pageIndex ?? model.store.readingState(paperID: paper.id).pageIndex
            guard indices.allSatisfy({ $0 == pageIndex }) else { throw PaperDeskError.invalid("当前范围为“当前页”，只能读取当前页") }
        case .document:
            break
        }
    }

    private func readPages(paper: Paper, pageIndices: [Int]) throws -> JSONValue {
        let scope = model.scope(forPaperID: paper.id)
        try checkPageScope(paper: paper, indices: pageIndices)
        let pages = try pdfPages(paper: paper, indices: pageIndices)
        var total = 0
        var truncated = false
        var values: [JSONValue] = []
        for page in pages {
            let remaining = max(0, 40_000 - total)
            let text = String(page.text.prefix(remaining))
            total += text.count
            truncated = truncated || text.count < page.text.count
            values.append(.object(["pageIndex": .number(Double(page.index)), "pageLabel": .string(page.label), "text": .string(text), "truncated": .bool(text.count < page.text.count)]))
            if total >= 40_000 { break }
        }
        return .object(["paperID": .string(paper.id), "scope": .string(scope.rawValue), "pages": .array(values), "truncated": .bool(truncated)])
    }

    private func pageFromCandidateID(_ id: String) -> Int? {
        guard id.first == "P", let separator = id.firstIndex(of: "S") else { return nil }
        let page = String(id[id.index(after: id.startIndex)..<separator])
        guard let oneBased = Int(page), oneBased > 0 else { return nil }
        return oneBased - 1
    }
}
