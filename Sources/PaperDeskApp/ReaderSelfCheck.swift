import AppKit
import Combine
import CoreText
import Foundation
import ImageIO
import PDFKit
import PaperDeskCore
import PaperDeskStorage
import PaperDeskBridge
import SwiftUI
import SwiftMath

@MainActor
enum ReaderSelfCheck {
    static func checkMathFonts() throws {
        var inline = MathImage(latex: #"E_n \psi_n"#, fontSize: 16, textColor: .black, labelMode: .text)
        var display = MathImage(latex: #"\frac{\alpha_i^2}{\sqrt{x}} + \int_0^\infty e^{-t^2}\,dt"#,
                                fontSize: 18, textColor: .black, labelMode: .display)
        let (_, inlineImage, _) = inline.asImage()
        let (_, displayImage, _) = display.asImage()
        guard let inlineImage, let displayImage, inlineImage.size.width > 0,
              displayImage.size.height > inlineImage.size.height,
              displayImage.tiffRepresentation != nil else {
            throw PaperDeskError.invalid("无法用应用内公式字体排版 LaTeX。")
        }
        print("PASS: bundled fonts render native inline math and display fractions, scripts and integrals")

        let alignedFormula = #"\begin{aligned} a &:\quad -\frac12 \\ b &= 2 \end{aligned}"#
        var aligned = MathImage(latex: alignedFormula, fontSize: 18, textColor: .black,
                                labelMode: .display, textAlignment: .left)
        let (_, alignedImage, _) = aligned.asImage()
        guard let alignedImage, alignedImage.size.width > 0,
              alignedImage.size.height > 0, alignedImage.tiffRepresentation != nil else {
            throw PaperDeskError.invalid("多行公式中的带空格负号无法排版。")
        }

        func assertMinusType(in latex: String, _ expected: MTMathAtomType) throws {
            var error: NSError?
            guard let list = MTMathListBuilder.build(fromString: latex, error: &error), error == nil else {
                throw PaperDeskError.invalid("公式回归样例无法解析：\(latex)")
            }
            let operators = list.finalized.atoms.filter {
                $0.type == .binaryOperator || $0.type == .unaryOperator
            }
            guard operators.count == 1, operators[0].type == expected else {
                throw PaperDeskError.invalid("公式中的负号分类错误：\(latex)")
            }
        }
        try assertMinusType(in: #":\quad -\frac12"#, .unaryOperator)
        try assertMinusType(in: #"= \quad \displaystyle -\frac12"#, .unaryOperator)
        try assertMinusType(in: #"x \quad - y"#, .binaryOperator)
        try assertMinusType(in: #"x-\quad =y"#, .unaryOperator)
        try assertMinusType(in: #"x-\quad"#, .unaryOperator)
        print("PASS: aligned formulas preserve unary minus after spacing and style commands")
        try checkReplyFormulas()
    }

    private static func checkReplyFormulas() throws {
        let supported = [
            #"x+\textcolor{#FF0000}{\frac12}"#, #"a\textcolor{red}{}"#,
            #"x=\textcolor{#008800}{\sqrt{x}}"#, #"\overline{x}^{\frac12}"#,
            #"\overline{y}_{\frac{1}{n}}"#, #"\begin{aligned}a&=1\\b&:\quad -\frac12\end{aligned}"#,
            #"\begin{pmatrix}1&2\\3&4\end{pmatrix}"#, #"\dfrac{x}{y}+\sqrt[3]{z}"#
        ]
        let fallbackCases = [
            #"\sqrt[}x"#, #"\left(x"#, #"\begin{matrix}a&b"#, #"x+\unknown{x}"#,
            #"\begin{matrix}{a\\b\\c}\end{matrix}"#, #"x+\frac{1}"#, #"\sqrt"#, "x^",
            #"x+\text{中文}"#, #"\quad"#, String(repeating: "{", count: 400) + "x" + String(repeating: "}", count: 400),
            String(repeating: "x", count: LatexSubset.maximumBytes),
            String(repeating: "x", count: LatexSubset.maximumBytes + 1)
        ]
        for mode in [MTMathUILabelMode.text, .display] {
            func render(_ formula: String) -> NativeMathImage? {
                NativeMathImage.render(formula, fontSize: 18, mode: mode, color: .black,
                                       bitmapScale: mode == .text ? 2 : 0)
            }
            for formula in supported {
                guard let result = render(formula), result.image.tiffRepresentation != nil else {
                    throw PaperDeskError.invalid("回复公式未能正常排版 \(formula)")
                }
            }
            for formula in fallbackCases where render(formula) != nil {
                throw PaperDeskError.invalid("异常公式未保留原文 \(formula.prefix(40))")
            }
            guard render("x+1") != nil else { throw PaperDeskError.invalid("异常公式影响了后续排版。") }
        }
        guard MTMathListBuilder.build(fromString: #"\sqrt[}x"#) == nil else {
            throw PaperDeskError.invalid("根指数括号不匹配时应停止解析。")
        }
        print("PASS: inline and display formulas handle colors, compound scripts, malformed and oversized input")
    }

    private static func projectFixture(at directory: URL) throws -> (AppModel, Paper) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("Synthetic quantum reading sample.pdf")
        try SamplePDF.create(at: source)
        guard let preferences = UserDefaults(suiteName: "paperdesk.selfcheck." + directory.lastPathComponent) else {
            throw PaperDeskError.invalid("无法打开自检设置。")
        }
        let model = try AppModel(store: LibraryStore(rootURL: directory.appendingPathComponent("library")), preferences: preferences)
        model.openPDF(url: source)
        guard model.scope == .document else {
            throw PaperDeskError.invalid("新打开的文献未默认允许读取全文。")
        }
        model.scope = .selection
        guard let paper = model.selectedPaper, let pdf = model.document,
              let assumptions = pdf.findString("For a time-independent Hamiltonian", withOptions: []).first else {
            throw PaperDeskError.invalid("测试 PDF 的条件段落无法定位。")
        }
        let targets = [CGRect(x: 43, y: 533, width: 460, height: 25), CGRect(x: 43, y: 640, width: 460, height: 29)]
        for (index, bounds) in targets.enumerated() {
            guard let page = pdf.page(at: index) else { throw PaperDeskError.missing("缺少公式测试页。") }
            model.captureRegion(pageIndex: index, bounds: bounds, imageData: try PDFRegionRenderer.render(page: page, bounds: bounds))
        }
        model.captureSelection(assumptions, document: pdf)
        model.setReadingGoal("比较本征态关系和时间演化式，指出时不变条件。")
        let viewport = PageRegion(pageIndex: 1, x: 0, y: 300, width: 612, height: 460)
        model.recordDisplayedPage(1, visibleRegions: [viewport])
        guard model.activeSelections.map(\.label) == ["A", "B", "C"],
              model.activeSelections.map(\.context.pageIndex) == [0, 1, 1] else {
            throw PaperDeskError.invalid("跨页公式选区顺序或页码有误。")
        }
        return (model, paper)
    }

    static func checkGoalReading() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-goals-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, paperA) = try projectFixture(at: directory)
        guard model.createGoalSession(title: "Derive the time evolution"),
              let goal = model.activeGoalSession else {
            throw PaperDeskError.invalid("目标自检未能保存主目标。")
        }

        func tool(_ service: ReaderTools, _ name: String, _ arguments: [String: JSONValue] = [:]) throws -> JSONValue {
            let result = service.handle(BridgeRequest(method: name, arguments: .object(arguments))).result
            guard let result, result["isError"].boolValue != true else {
                throw PaperDeskError.invalid("目标自检调用失败：\(name) \(model.errorMessage ?? "")")
            }
            return result["structuredContent"]
        }

        func archive(_ service: ReaderTools, snapshotID: String, question: String, answer: String, key: String,
                     suggestion: JSONValue = .null, previousDiscussionID: String? = nil,
                     clientName: String? = nil) throws -> String {
            var arguments: [String: JSONValue] = [
                "snapshot_id": .string(snapshotID), "question": .string(question), "answer": .string(answer),
                "source_context_ids": .array([]), "idempotency_key": .string(key), "goal_suggestion": suggestion
            ]
            if let previousDiscussionID { arguments["previous_discussion_id"] = .string(previousDiscussionID) }
            if let clientName { arguments["_client_name"] = .string(clientName) }
            let reply = try tool(service, "save_discussion", arguments)
            guard let messageID = reply["message_id"].stringValue else {
                throw PaperDeskError.invalid("目标自检没有归档回答。")
            }
            return messageID
        }

        let serviceA = ReaderTools(model: model, boundPaperID: paperA.id, boundDocumentHash: paperA.fileHash)
        let legacyReadingInstructions = try model.store.chatSession(paperID: paperA.id).readingInstructions
        let liveBeforeTask = try tool(serviceA, "reading_status")
        guard liveBeforeTask["current_goal"]["goal_id"] == .string(goal.id),
              liveBeforeTask["current_goal"]["goal_title"] == .string(goal.title),
              liveBeforeTask["current_goal"]["task_id"] == .null,
              liveBeforeTask["current_goal"]["task_title"] == .null,
              liveBeforeTask["reading_instructions"].stringValue == legacyReadingInstructions,
              liveBeforeTask["reading_goal"].stringValue == goal.title,
              liveBeforeTask["goal_tracking"] == .null else {
            throw PaperDeskError.invalid("实时阅读状态没有同时保留旧阅读说明和当前主目标。")
        }
        let ordinary = try tool(serviceA, "capture_reading_state")
        guard ordinary["current_goal"]["goal_id"] == .string(goal.id),
              ordinary["current_goal"]["goal_title"] == .string(goal.title),
              ordinary["goal_tracking"]["goal_id"] == .string(goal.id),
              ordinary["goal_tracking"]["task_id"] == .null,
              ordinary["goal_suggestion_parent"]["goal_id"] == .string(goal.id),
              ordinary["goal_suggestion_parent"]["task_id"] == .null,
              ordinary["reading_instructions"].stringValue == legacyReadingInstructions,
              ordinary["reading_goal"].stringValue == goal.title else {
            throw PaperDeskError.invalid("普通外部阅读快照没有显示同文献当前目标，或混淆了旧阅读说明。")
        }
        let standaloneBeforeTask = try tool(serviceA, "capture_reading_state", ["goal_assignment": .string("none")])
        guard standaloneBeforeTask.objectValue?["current_goal"] == nil,
              standaloneBeforeTask["goal_tracking"] == .null,
              standaloneBeforeTask["goal_suggestion_parent"] == .null else {
            throw PaperDeskError.invalid("明确要求独立问答时仍泄露了当前阅读目标。")
        }
        let first = try tool(serviceA, "capture_reading_state", ["goal_assignment": .string("current")])
        let question = "Why does the operator exponential become a phase?"
        guard first["goal_tracking"]["goal_id"].stringValue == goal.id,
              first["goal_suggestion_parent"]["goal_id"].stringValue == goal.id,
              let firstID = first["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("外部客户端没有取得当前目标。")
        }
        let advice = "就你的目标而言，先检查哈密顿量是否显含时间。"
        let guidedAnswer = "Use the power series.\n\n" + advice
        guard ReadingGuidance.tail(in: guidedAnswer + "\n") == advice,
              ReadingGuidance.tail(in: advice) == nil,
              ReadingGuidance.tail(in: guidedAnswer + "\n继续解释") == nil,
              ReadingGuidance.tail(in: guidedAnswer + String(repeating: "x", count: 160)) == nil else {
            throw PaperDeskError.invalid("阅读建议误匹配了正文，或没有识别末行。")
        }
        let firstMessageID = try archive(serviceA, snapshotID: firstID, question: question, answer: guidedAnswer,
                                         key: "goal-origin", suggestion: .object([
                                            "title": .string("Expand the operator exponential"), "evidence": .string(question)
                                         ]))
        let hiddenAdvice = try tool(serviceA, "capture_reading_state")
        model.scope = .document
        let advised = try tool(serviceA, "capture_reading_state")
        let independent = try tool(serviceA, "capture_reading_state", ["goal_assignment": .string("none")])
        let oldSnapshot = try tool(serviceA, "get_reading_snapshot", ["snapshot_id": .string(firstID)])
        guard hiddenAdvice["reading_adviser"]["recent_guidance"] == .array([]),
              advised["reading_adviser"]["recent_guidance"] == .array([.string(advice)]),
              try tool(serviceA, "reading_status")["reading_adviser"]["recent_guidance"] == .array([.string(advice)]),
              independent["reading_adviser"]["recent_guidance"] == .array([]),
              oldSnapshot["reading_adviser"]["recent_guidance"] == .array([]) else {
            throw PaperDeskError.invalid("阅读顾问未按目标、快照时间或分享范围隔离既有建议。")
        }
        guard model.hasUnreadWrite(.discussion, paperID: paperA.id),
              let firstMessage = model.discussion.first(where: { $0.id == firstMessageID }),
              let suggestion = firstMessage.goalSuggestion,
              model.activeGoalSession?.tasks.isEmpty == true,
              model.createGoalTask(title: suggestion.title, from: firstMessage),
              let taskLink = model.activeGoalLink, let taskID = taskLink.taskID else {
            throw PaperDeskError.invalid("未能从真实追问采纳子目标。")
        }
        let liveWithTask = try tool(serviceA, "reading_status")
        guard liveWithTask["reading_adviser"]["recent_guidance"] == .array([]) else {
            throw PaperDeskError.invalid("子目标继承了其他阶段的顾问建议。")
        }
        model.scope = .selection
        let currentWithTask = liveWithTask["current_goal"]
        guard currentWithTask["goal_id"] == .string(goal.id),
              currentWithTask["goal_title"] == .string(goal.title),
              currentWithTask["task_id"] == .string(taskID),
              currentWithTask["task_title"] == .string(suggestion.title),
              liveWithTask["reading_instructions"].stringValue == legacyReadingInstructions,
              liveWithTask["reading_goal"].stringValue == goal.title else {
            throw PaperDeskError.invalid("实时阅读状态没有显示刚确认的子目标。")
        }

        // Save after a task switch, then continue the same chat from a
        // client that has no project hooks. The old answer must stay put.
        let genericService = ReaderTools(model: model, clientConversationID: "generic-first-connection")
        let captured = try tool(genericService, "capture_reading_state", ["_client_name": .string("GenericTest")])
        guard let capturedID = captured["snapshot_id"].stringValue,
              captured["goal_tracking"]["task_id"] == .string(taskID),
              captured["goal_context"]["path"].arrayValue?.last?["id"] == .string(taskID) else {
            throw PaperDeskError.invalid("未绑定项目的外部客户端没有读到当前子目标。")
        }
        let switchedLink = try model.addReadingGoalTask(title: "Check the time-dependent correction",
            question: "What changes with time?", source: goal.source, parent: ReadingGoalLink(goalID: goal.id))
        guard let switchedTaskID = switchedLink.taskID, switchedTaskID != taskID,
              model.activeGoalLink == switchedLink else {
            throw PaperDeskError.invalid("无法切换到另一个具体子目标来验证续问。")
        }
        let followupMessageID = try archive(genericService, snapshotID: capturedID,
            question: "What condition makes the phase derivation valid?", answer: "Time independence.",
            key: "goal-followup-first", clientName: "GenericTest")
        let previous: [String: JSONValue] = ["previous_discussion_id": .string(followupMessageID),
                                             "_client_name": .string("GenericTest")]
        let continuedSnapshot = try tool(serviceA, "capture_reading_state", previous)
        var explicitPrevious = previous
        explicitPrevious["goal_assignment"] = .string("previous")
        let historical = try tool(serviceA, "capture_reading_state", explicitPrevious)
        guard let continuedSnapshotID = continuedSnapshot["snapshot_id"].stringValue,
              continuedSnapshot["goal_tracking"]["task_id"] == .string(switchedTaskID),
              continuedSnapshot["goal_context"]["path"].arrayValue?.last?["id"] == .string(switchedTaskID),
              historical["goal_tracking"]["task_id"] == .string(taskID) else {
            throw PaperDeskError.invalid("续问没有跟随本篇新任务，或无法明确沿用旧任务。")
        }
        let continuedMessageID = try archive(serviceA, snapshotID: continuedSnapshotID,
            question: "Then what changes when the Hamiltonian depends on time?", answer: "The simple phase form no longer follows.",
            key: "goal-followup-second", previousDiscussionID: followupMessageID, clientName: "GenericTest")
        let turns = try model.store.chatSession(paperID: paperA.id).messages
            .filter { $0.id == followupMessageID || $0.id == continuedMessageID }
        guard turns.count == 2, turns[0].conversationID != nil, turns[0].conversationID == turns[1].conversationID,
              try model.store.readingGoalLink(paperID: paperA.id, messageID: followupMessageID) == taskLink,
              try model.store.readingGoalLink(paperID: paperA.id, messageID: continuedMessageID) == switchedLink else {
            throw PaperDeskError.invalid("对话中途切换任务后，旧回答或新回答没有归入各自的子目标。")
        }
        print("PASS: external clients keep the conversation while each answer follows the task captured at question time")

        let sourceB = directory.appendingPathComponent("Supplement.pdf")
        guard let copy = PDFDocument(url: model.store.readingPDFURL(for: paperA)) else {
            throw PaperDeskError.invalid("无法准备跨文献目标自检。")
        }
        copy.removePage(at: 0)
        guard copy.write(to: sourceB) else { throw PaperDeskError.invalid("无法保存目标自检补充文献。") }
        model.openPDF(url: sourceB)
        guard let paperB = model.selectedPaper, paperB.id != paperA.id else {
            throw PaperDeskError.invalid("目标自检没有打开另一篇 PDF。")
        }
        let serviceB = ReaderTools(model: model, boundPaperID: paperB.id, boundDocumentHash: paperB.fileHash)
        let referenceA = model.goalReference(taskLink) ?? ""
        let denied = serviceB.handle(BridgeRequest(method: "get_goal_context",
            arguments: .object(["number": .string(referenceA)]))).result
        let unboundContext = try tool(ReaderTools(model: model), "get_goal_context", ["number": .string(referenceA)])
        guard paperA.projectCode == "P001", paperB.projectCode == "P002",
              denied?["isError"].boolValue == true,
              unboundContext["path"].arrayValue?.last?["reference"].stringValue == referenceA else {
            throw PaperDeskError.invalid("Goal references failed to resolve by project or crossed a bound client's paper.")
        }
        let paperBStatus = try tool(serviceB, "reading_status")
        guard paperBStatus["current_goal"] == .null,
              paperBStatus["goal_tracking"] == .null,
              model.hasUnreadWrite(.discussion, paperID: paperA.id),
              !model.hasUnreadWrite(.discussion, paperID: paperB.id),
              model.readingGoalProgress.phase == .needsMotivation,
              model.readingGoalProgress.goals.isEmpty else {
            throw PaperDeskError.invalid("切换到另一篇文献后泄露了原文献的当前目标。")
        }
        let paperBOrdinary = try tool(serviceB, "capture_reading_state")
        guard paperBOrdinary["current_goal"] == .null,
              paperBOrdinary["goal_tracking"] == .null,
              paperBOrdinary["goal_suggestion_parent"] == .null else {
            throw PaperDeskError.invalid("另一篇文献的普通阅读快照意外继承了原文献的目标建议父级。")
        }
        let second = try tool(serviceB, "capture_reading_state", ["goal_assignment": .string("current")])
        guard second["current_goal"] == .null, second["goal_tracking"] == .null,
              model.activeGoalLink == nil,
              let secondID = second["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("另一篇文献继承了原文献的活动目标。")
        }
        let secondMessageID = try archive(serviceB, snapshotID: secondID, question: "What is the series result?",
                                          answer: "Each power acts by the corresponding eigenvalue power.", key: "goal-evidence")
        let focusWhileAway = try tool(serviceA, "capture_reading_state", ["goal_assignment": .string("current")])
        guard try model.store.readingGoalLink(paperID: paperB.id, messageID: secondMessageID) == nil,
              model.hasUnreadWrite(.discussion, paperID: paperB.id),
              model.createGoalSession(title: "Check the supplemental result"), let supplement = model.activeGoalLink,
              focusWhileAway["goal_tracking"]["task_id"].stringValue == switchedTaskID else {
            throw PaperDeskError.invalid("项目连接没有保留其文献自己的活动目标。")
        }
        model.openPaper(paperA)
        guard model.activeGoalLink == switchedLink else { throw PaperDeskError.invalid("返回文献未恢复该文献的子目标。") }
        model.openPaper(paperB)
        guard model.activeGoalLink == supplement else { throw PaperDeskError.invalid("补充文献未恢复其当前目标。") }
        model.pauseGoalTracking()
        model.openPaper(paperA)
        guard model.activeGoalLink == switchedLink else { throw PaperDeskError.invalid("暂停一篇文献影响了另一篇。") }

        // Seed a link created by the earlier cross-paper workflow. It should be
        // navigable from history without becoming the parent of new questions.
        try model.store.setReadingGoalLink(taskLink, paperID: paperB.id, messageID: secondMessageID)
        let continued = try tool(serviceB, "capture_reading_state", ["previous_discussion_id": .string(secondMessageID)])
        guard continued["goal_tracking"] == .null,
              let currentGoal = model.activeGoalSession,
              let legacySource = model.goalSources(for: currentGoal).first(where: { $0.messageID == secondMessageID }) else {
            throw PaperDeskError.invalid("历史跨文献关联不可访问，或仍在影响新问答。")
        }
        model.openGoalSource(legacySource)
        guard model.selectedPaper?.id == paperB.id, model.goalDiscussionNavigationID == secondMessageID,
              model.activeGoalLink == nil else { throw PaperDeskError.invalid("历史来源没有跳回对应文献。") }
        model.openPaper(paperA)
        guard model.resolveGoalTask(switchedTaskID, understanding: "Check the time-dependent correction."),
              model.resolveGoalTask(taskID, understanding: "Apply the series term by term."),
              model.completeGoalSession(understanding: "I can derive the phase from the eigenvalue equation."),
              let closed = try model.store.readingGoals().first(where: { $0.id == goal.id }),
              closed.finalRecord?.contains("Apply the series term by term.") == true,
              closed.finalRecord?.contains("I can derive the phase") == true,
              try model.store.activeReadingGoal(paperID: paperA.id) == nil else {
            throw PaperDeskError.invalid("目标结项没有保留读者的理解记录。")
        }
        print("PASS: per-paper focus, independent pause, project-bound tracking and historical sources")
        model.openPaper(paperB)

        func expectToolError(_ service: ReaderTools, _ name: String,
                             _ arguments: [String: JSONValue] = [:]) throws {
            let result = service.handle(BridgeRequest(method: name, arguments: .object(arguments))).result
            guard result?["isError"].boolValue == true else {
                throw PaperDeskError.invalid("目标自检意外接受了调用：\(name)")
            }
        }

        let proposalSnapshot = try tool(serviceA, "capture_reading_state")
        guard let proposalID = proposalSnapshot["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("主目标提议缺少阅读状态。")
        }
        let proposalAnswer = try archive(serviceA, snapshotID: proposalID, question: "Suggest a top-level reading goal.",
                                         answer: "We could study the condition under which equation (3) holds.", key: "propose-goal")
        let proposalOptions = JSONValue.array([
            .object(["title": .string("Explain the time-independence assumption"), "reason": .string("It gives equation (3).")]),
            .object(["title": .string("Derive the evolution phase")])
        ])
        let revisedOptions = JSONValue.array([
            .object(["title": .string("Explain the revised time-independence assumption"), "reason": .string("The revised draft is more precise.")]),
            .object(["title": .string("Derive the evolution phase from equation (3)")])
        ])
        let proposalArgs: [String: JSONValue] = [
            "snapshot_id": .string(proposalID),
            "discussion_id": .string(proposalAnswer),
            "kind": .string("overall"),
            "options": proposalOptions
        ]
        let proposalTool = MCPProtocol.readingGoalProposalTool
        let statusTool = MCPProtocol.readingGoalProposalStatusTool
        let replaceTool = "replace_reading_goal_proposal"
        let withdrawTool = "withdraw_reading_goal_proposal"
        let statusArgs = ["proposal_id": JSONValue.string(proposalID)]
        let initialProposal = try tool(serviceA, proposalTool, proposalArgs)
        guard initialProposal["status"] == .string("pending"),
              initialProposal["proposal_id"] == .string(proposalID),
              initialProposal["revision"].intValue == 1,
              initialProposal["kind"] == .string("overall"),
              model.hasUnreadWrite(.goal, paperID: paperA.id),
              !model.hasUnreadWrite(.goal, paperID: paperB.id),
              try model.store.readingGoalProposalDrafts().count == 1,
              model.readingGoalReviewRequest == nil,
              model.pendingOverallReadingProposals(paperID: paperA.id).map(\.id) == [proposalID],
              model.activeGoalSession == nil,
              try model.store.readingGoalLink(paperID: paperA.id, messageID: proposalAnswer) == nil else {
            throw PaperDeskError.invalid("另一篇文献的主目标提议未保存在对应文献，或提前写入了目标。")
        }
        // Repeating the same request is idempotent: it returns the current
        // draft without opening another native confirmation panel.
        model.markWritesAsRead(.goal, paperID: paperA.id)
        let repeatedProposal = try tool(serviceA, proposalTool, proposalArgs)
        guard repeatedProposal["proposal_id"] == .string(proposalID),
              repeatedProposal["revision"].intValue == 1,
              !model.hasUnreadWrite(.goal, paperID: paperA.id),
              model.hasUnreadWrite(.discussion, paperID: paperA.id),
              model.pendingOverallReadingProposals(paperID: paperA.id).count == 1 else {
            throw PaperDeskError.invalid("相同目标草稿重试时没有保持幂等。")
        }

        let replaced = try tool(serviceA, replaceTool, [
            "proposal_id": .string(proposalID), "revision": .number(1), "options": revisedOptions
        ])
        guard replaced["status"] == .string("pending"),
              replaced["proposal_id"] == .string(proposalID),
              replaced["revision"].intValue == 2,
              replaced["kind"] == .string("overall"),
              model.readingGoalReviewRequest == nil,
              model.pendingOverallReadingProposals(paperID: paperA.id).first?.revision == 2 else {
            throw PaperDeskError.invalid("替换主目标草稿没有更新同一条提议。")
        }
        let reopened = try AppModel(store: LibraryStore(rootURL: model.store.rootURL))
        guard reopened.pendingOverallReadingProposals(paperID: paperA.id).first?.revision == 2,
              reopened.hasUnreadWrite(.goal, paperID: paperA.id),
              reopened.hasUnreadWrite(.discussion, paperID: paperB.id) else {
            throw PaperDeskError.invalid("重启后丢失了外部客户端提交的主目标草案或新写入提醒。")
        }
        print("PASS: saved answers and goal drafts raise independent per-paper alerts, including after restart")

        var staleConfirmationRejected = false
        do {
            try model.confirmReadingGoalProposal(id: proposalID, revision: 1, title: "Stale title")
        } catch {
            staleConfirmationRejected = true
        }
        model.cancelReadingGoalProposal(id: proposalID, revision: 1)
        let afterStaleActions = try tool(serviceA, statusTool, statusArgs)
        guard staleConfirmationRejected,
              afterStaleActions["status"] == .string("pending"),
              afterStaleActions["revision"].intValue == 2,
              model.activeGoalSession == nil else {
            throw PaperDeskError.invalid("旧版本的确认或取消错误地处理了已替换的目标草稿。")
        }

        let editedTitle = "Show where time independence is needed in equation (3)"
        do {
            try model.confirmReadingGoalProposal(id: proposalID, revision: 2, title: editedTitle)
            throw PaperDeskError.invalid("在另一篇文献中确认了主目标草稿。")
        } catch PaperDeskError.conflict { }
        model.openPaper(paperA)
        try model.confirmReadingGoalProposal(id: proposalID, revision: 2, title: editedTitle)
        let accepted = try tool(serviceA, statusTool, statusArgs)
        let resumed = try tool(serviceA, "capture_reading_state", ["goal_proposal_id": .string(proposalID)])
        guard accepted["status"] == .string("accepted"),
              accepted["revision"].intValue == 2,
              accepted["kind"] == .string("overall"),
              accepted["goal_title"] == .string(editedTitle),
              accepted["task_id"] == .null,
              let approvedGoal = model.activeGoalSession, approvedGoal.source.paperID == paperA.id,
              model.selectedPaper?.id == paperA.id,
              model.pendingOverallReadingProposals(paperID: paperA.id).isEmpty,
              try model.store.readingGoalLink(paperID: paperA.id, messageID: proposalAnswer)?.goalID == approvedGoal.id,
              resumed["goal_tracking"]["goal_id"] == .string(approvedGoal.id) else {
            throw PaperDeskError.invalid("确认主目标未保留修改后的目标、原文或续问归属。")
        }
        try expectToolError(serviceA, replaceTool, [
            "proposal_id": .string(proposalID), "revision": .number(2), "options": proposalOptions
        ])

        func archiveGoalRequest(_ question: String) throws -> (JSONValue, [String: JSONValue]) {
            let snapshot = try tool(serviceA, "capture_reading_state")
            let args: [String: JSONValue] = [
                "snapshot_id": snapshot["snapshot_id"], "question": .string(question),
                "answer": .string("Let's clarify the basic definitions.")
            ]
            return (try tool(serviceA, "save_discussion", args), args)
        }
        let (taskReply, taskRequest) = try archiveGoalRequest("先梳理一下基础概念，作为第一个小任务，解释什么是厄米算符，以及它怎样作用在本征态上。")
        let taskReceipt = taskReply["goal_draft"]
        let retry = try tool(serviceA, "save_discussion", taskRequest)
        guard let childID = taskReceipt["proposal_id"].stringValue,
              taskReceipt["status"] == .string("pending"), taskReceipt["kind"] == .string("subgoal"),
              taskReply["receipt"].stringValue?.contains(L("子目标草案待确认", "Subgoal draft awaiting confirmation")) == true,
              taskReceipt["source"]["message_id"] == taskReply["message_id"],
              retry["message_id"] == taskReply["message_id"], retry["goal_draft"]["proposal_id"] == .string(childID),
              model.pendingChildReadingProposals(goalID: approvedGoal.id).map(\.id) == [childID],
              model.activeGoalSession?.tasks.isEmpty == true else {
            throw PaperDeskError.invalid("明确提出小任务的问答没有补齐唯一的待确认草案。")
        }
        let (ordinaryReply, _) = try archiveGoalRequest("所以当前任务实际上是要解释时间演化的相位？")
        let (negated, _) = try archiveGoalRequest("先不要创建子目标，只解释这个公式。")
        let (main, _) = try archiveGoalRequest("请创建一个主目标：理解测量方案。")
        guard ordinaryReply["goal_draft"] == .null, negated["goal_draft"] == .null,
              let mainID = main["goal_draft"]["proposal_id"].stringValue,
              main["goal_draft"]["kind"] == .string("overall"),
              try tool(serviceA, "reading_status")["pending_main_goals"].arrayValue?.first?["proposal_id"] == .string(mainID)
        else { throw PaperDeskError.invalid("草案补齐混淆了普通问题、否定要求或主目标。") }
        model.cancelReadingGoalProposal(id: childID, revision: 1)
        model.cancelReadingGoalProposal(id: mainID, revision: 1)
        print("PASS: explicit goal requests create one editable pending draft, ordinary questions stay unchanged")

        let cancelSnapshot = try tool(serviceA, "capture_reading_state")
        guard let cancelID = cancelSnapshot["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("取消目标提议自检缺少阅读状态。")
        }
        _ = try tool(serviceA, proposalTool, ["snapshot_id": .string(cancelID), "kind": .string("overall"),
                                              "options": proposalOptions])
        guard model.readingGoalReviewRequest?.proposalID == cancelID else {
            throw PaperDeskError.invalid("当前文献的主目标草稿没有进入待确认状态。")
        }
        model.cancelReadingGoalProposal(id: cancelID, revision: 1)
        let cancelled = try tool(serviceA, statusTool, ["proposal_id": .string(cancelID)])
        guard cancelled["status"] == .string("cancelled"), cancelled["revision"].intValue == 1,
              model.activeGoalSession?.id == approvedGoal.id else {
            throw PaperDeskError.invalid("取消候选提议后改变了正在推进的主目标。")
        }

        // Put the accepted main goal on a real parent task, then exercise a
        // sub-goal draft that can be withdrawn without changing that task.
        model.openPaper(paperA)
        guard let proposalMessage = model.discussion.first(where: { $0.id == proposalAnswer }),
              model.createGoalTask(title: "Explain the time-independence assumption", from: proposalMessage),
              let parentGoal = model.activeGoalSession, parentGoal.id == approvedGoal.id,
              let parentTaskID = parentGoal.currentTaskID else {
            throw PaperDeskError.invalid("目标自检无法建立子目标的父任务。")
        }
        let subgoalQuestion = "How is the evolution phase derived from equation (3)?"
        let subgoalOptions = JSONValue.array([
            .object(["title": .string("Derive the evolution phase step by step"), "reason": .string("It is the next missing link.")]),
            .object(["title": .string("Check the phase against the eigenvalue equation")])
        ])
        let smallDraftSnapshot = try tool(serviceA, "capture_reading_state", ["goal_assignment": .string("current")])
        guard let smallDraftID = smallDraftSnapshot["snapshot_id"].stringValue,
              smallDraftSnapshot["goal_tracking"]["goal_id"] == .string(approvedGoal.id),
              smallDraftSnapshot["goal_tracking"]["task_id"] == .string(parentTaskID) else {
            throw PaperDeskError.invalid("子目标草稿没有冻结当前的主目标和父任务。")
        }
        let smallDraft = try tool(serviceA, proposalTool, [
            "snapshot_id": .string(smallDraftID), "kind": .string("subgoal"),
            "question": .string(subgoalQuestion), "options": subgoalOptions
        ])
        guard smallDraft["status"] == .string("pending"),
              smallDraft["revision"].intValue == 1,
              smallDraft["kind"] == .string("subgoal"),
              model.readingGoalReviewRequest?.proposalID == smallDraftID,
              model.pendingChildReadingProposals(goalID: approvedGoal.id).map(\.id) == [smallDraftID] else {
            throw PaperDeskError.invalid("子目标提议没有带上当前父目标并进入目标树。")
        }
        let revisedSubgoalOptions = JSONValue.array([
            .object(["title": .string("Derive the revised evolution phase step by step"), "reason": .string("The revised draft keeps the same parent.")]),
            .object(["title": .string("Check the revised phase against the eigenvalue equation")])
        ])
        let replacedSubgoal = try tool(serviceA, replaceTool, [
            "proposal_id": .string(smallDraftID), "revision": .number(1), "options": revisedSubgoalOptions
        ])
        guard replacedSubgoal["status"] == .string("pending"),
              replacedSubgoal["revision"].intValue == 2,
              replacedSubgoal["kind"] == .string("subgoal"),
              model.readingGoalReviewRequest?.proposalID == smallDraftID,
              model.pendingChildReadingProposals(goalID: approvedGoal.id).first?.revision == 2 else {
            throw PaperDeskError.invalid("替换子目标草稿没有保留父目标并更新目标树中的版本。")
        }
        let reopenedChildModel = try AppModel(store: LibraryStore(rootURL: model.store.rootURL))
        guard reopenedChildModel.pendingChildReadingProposals(goalID: approvedGoal.id).map(\.id) == [smallDraftID],
              reopenedChildModel.pendingChildReadingProposals(goalID: approvedGoal.id).first?.revision == 2 else {
            throw PaperDeskError.invalid("重启后没有恢复待确认的子目标草稿。")
        }
        let withdrawn = try tool(serviceA, withdrawTool, [
            "proposal_id": .string(smallDraftID), "revision": .number(2)
        ])
        guard withdrawn["status"] == .string("withdrawn"),
              withdrawn["revision"].intValue == 2,
              model.readingGoalReviewRequest == nil,
              model.pendingChildReadingProposals(goalID: approvedGoal.id).isEmpty,
              model.activeGoalSession?.id == approvedGoal.id,
              model.activeGoalSession?.currentTaskID == parentTaskID,
              model.activeGoalSession?.tasks.count == parentGoal.tasks.count else {
            throw PaperDeskError.invalid("撤回当前子目标草稿没有清除待确认提议，或改变父目标。")
        }

        // A fresh draft can be accepted under the same parent. The status and
        // the next reading snapshot must point to that exact accepted task.
        let acceptedDraftSnapshot = try tool(serviceA, "capture_reading_state", ["goal_assignment": .string("current")])
        guard let acceptedDraftID = acceptedDraftSnapshot["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("子目标确认自检缺少阅读状态。")
        }
        let acceptedDraft = try tool(serviceA, proposalTool, [
            "snapshot_id": .string(acceptedDraftID), "kind": .string("subgoal"),
            "question": .string(subgoalQuestion), "options": subgoalOptions
        ])
        guard acceptedDraft["status"] == .string("pending"), acceptedDraft["revision"].intValue == 1 else {
            throw PaperDeskError.invalid("新的子目标草稿没有进入待确认状态。")
        }
        let subgoalTitle = "Derive the evolution phase from equation (3)"
        try model.confirmReadingGoalProposal(id: acceptedDraftID, revision: 1, title: subgoalTitle)
        let acceptedSubgoal = try tool(serviceA, statusTool, ["proposal_id": .string(acceptedDraftID)])
        let acceptedProposal = model.readingGoalProposals[acceptedDraftID]?.proposal
        let acceptedOption = acceptedProposal?.options.first
        guard acceptedSubgoal["status"] == .string("accepted"),
              acceptedSubgoal["revision"].intValue == 1,
              acceptedSubgoal["kind"] == .string("subgoal"),
              acceptedSubgoal["goal_id"] == .string(approvedGoal.id),
              acceptedSubgoal["goal_title"] == .string(subgoalTitle),
              let acceptedTaskID = acceptedSubgoal["task_id"].stringValue,
              let goalAfterSubgoal = model.activeGoalSession,
              goalAfterSubgoal.id == approvedGoal.id,
              goalAfterSubgoal.currentTaskID == acceptedTaskID,
              goalAfterSubgoal.tasks.first(where: { $0.id == acceptedTaskID })?.parentTaskID == parentTaskID,
              goalAfterSubgoal.tasks.first(where: { $0.id == acceptedTaskID })?.relationship == acceptedOption?.reason,
              goalAfterSubgoal.tasks.first(where: { $0.id == acceptedTaskID })?.source == (acceptedOption?.source ?? acceptedProposal?.source) else {
            throw PaperDeskError.invalid("确认子目标没有挂在正确的父任务下。")
        }
        let resumedSubgoal = try tool(serviceA, "capture_reading_state", ["goal_proposal_id": .string(acceptedDraftID)])
        guard resumedSubgoal["goal_tracking"]["goal_id"] == .string(approvedGoal.id),
              resumedSubgoal["goal_tracking"]["task_id"] == .string(acceptedTaskID) else {
            throw PaperDeskError.invalid("恢复阅读时没有回到刚确认的子目标。")
        }

        // A normal same-paper snapshot follows the selected goal and task.
        // Freeze it, switch the active goal, and make sure both archiving and
        // a sub-goal proposal continue to use the frozen parent.  The answer
        // is linked immediately, while the new task still awaits confirmation.
        guard let frozenParent = model.activeGoalSession,
              frozenParent.id == approvedGoal.id,
              let frozenParentTaskID = frozenParent.currentTaskID,
              frozenParent.tasks.contains(where: { $0.id == frozenParentTaskID }) else {
            throw PaperDeskError.invalid("无法准备冻结目标父级自检。")
        }
        let frozenTaskIDs = frozenParent.tasks.map(\.id)
        let frozenSnapshot = try tool(serviceA, "capture_reading_state")
        guard let frozenSnapshotID = frozenSnapshot["snapshot_id"].stringValue,
              frozenSnapshot["goal_tracking"]["goal_id"] == .string(frozenParent.id),
              frozenSnapshot["goal_tracking"]["task_id"] == .string(frozenParentTaskID),
              frozenSnapshot["goal_suggestion_parent"]["goal_id"] == .string(frozenParent.id),
              frozenSnapshot["goal_suggestion_parent"]["task_id"] == .string(frozenParentTaskID) else {
            throw PaperDeskError.invalid("普通快照没有冻结当前目标和子目标。")
        }

        guard model.createGoalSession(title: "Temporarily compare another derivation"),
              let alternateGoal = model.activeGoalSession,
              alternateGoal.id != frozenParent.id,
              alternateGoal.tasks.isEmpty else {
            throw PaperDeskError.invalid("无法切换到另一个活动目标来测试冻结归属。")
        }
        let alternateGoalID = alternateGoal.id
        let frozenQuestion = "Which assumption closes the derivation gap?"
        let frozenMessageID = try archive(serviceA, snapshotID: frozenSnapshotID,
                                          question: frozenQuestion,
                                          answer: "The boundary condition supplies the missing step.",
                                          key: "frozen-suggestion-parent",
                                          suggestion: .object([
                                            "title": .string("Check the boundary-condition step"),
                                            "evidence": .string(frozenQuestion)
                                          ]))
        guard let frozenMessage = model.discussion.first(where: { $0.id == frozenMessageID }),
              frozenMessage.goalSuggestion?.title == "Check the boundary-condition step",
              try model.store.readingGoalLink(paperID: paperA.id, messageID: frozenMessageID)
                  == ReadingGoalLink(goalID: frozenParent.id, taskID: frozenParentTaskID),
              model.activeGoalSession?.id == alternateGoalID,
              try model.store.readingGoals().first(where: { $0.id == frozenParent.id })?.tasks.map(\.id) == frozenTaskIDs else {
            throw PaperDeskError.invalid("归档普通追问时没有保留冻结目标，或错误修改了目标树。")
        }

        let frozenProposal = try tool(serviceA, proposalTool, [
            "snapshot_id": .string(frozenSnapshotID),
            "discussion_id": .string(frozenMessageID),
            "kind": .string("subgoal"),
            "options": .array([
                .object(["title": .string("Check the boundary-condition step")]),
                .object(["title": .string("Re-derive the missing transition")])
            ])
        ])
        guard frozenProposal["status"] == .string("pending"),
              frozenProposal["proposal_id"] == .string(frozenSnapshotID),
              frozenProposal["kind"] == .string("subgoal"),
              frozenProposal["revision"].intValue == 1,
              model.readingGoalReviewRequest?.proposalID == frozenSnapshotID,
              model.pendingChildReadingProposals(goalID: frozenParent.id).map(\.id) == [frozenSnapshotID],
              model.activeGoalSession?.id == alternateGoalID,
              try model.store.readingGoalLink(paperID: paperA.id, messageID: frozenMessageID)
                  == ReadingGoalLink(goalID: frozenParent.id, taskID: frozenParentTaskID),
              try model.store.readingGoals().first(where: { $0.id == frozenParent.id })?.tasks.map(\.id) == frozenTaskIDs else {
            throw PaperDeskError.invalid("目标提议在确认前没有保留冻结父级，或提前修改了目标树。")
        }

        let frozenConfirmedTitle = "Check the boundary-condition step carefully"
        try model.confirmReadingGoalProposal(id: frozenSnapshotID, revision: 1, title: frozenConfirmedTitle)
        let frozenAccepted = try tool(serviceA, statusTool, ["proposal_id": .string(frozenSnapshotID)])
        guard frozenAccepted["status"] == .string("accepted"),
              frozenAccepted["goal_id"] == .string(frozenParent.id),
              frozenAccepted["goal_title"] == .string(frozenConfirmedTitle),
              let frozenAcceptedTaskID = frozenAccepted["task_id"].stringValue,
              let restoredParent = model.goalSessions.first(where: { $0.id == frozenParent.id }),
              model.activeGoalSession?.id == frozenParent.id,
              restoredParent.tasks.count == frozenTaskIDs.count + 1,
              restoredParent.tasks.first(where: { $0.id == frozenAcceptedTaskID })?.parentTaskID == frozenParentTaskID,
              try model.store.readingGoalLink(paperID: paperA.id, messageID: frozenMessageID)
                  == ReadingGoalLink(goalID: frozenParent.id, taskID: frozenAcceptedTaskID) else {
            throw PaperDeskError.invalid("确认后子目标没有回到原先冻结的父级。")
        }
        try checkExternalReadingGoalTurns()
        print("PASS: external main goals stay with their paper; inline goal panels retain revision, withdrawal and continuation behavior")
    }

    private static func checkExternalReadingGoalTurns() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-turns-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, paper) = try projectFixture(at: directory)
        guard model.createGoalSession(title: "External turn fixture"),
              let root = model.activeGoalSession else {
            throw PaperDeskError.invalid("无法准备外部阅读回合目标。")
        }
        guard let preferences = UserDefaults(suiteName: "paperdesk.selfcheck." + directory.lastPathComponent) else {
            throw PaperDeskError.invalid("无法打开外部阅读回合自检设置。")
        }

        let service = ReaderTools(model: model, boundPaperID: paper.id, boundDocumentHash: paper.fileHash)
        let conversationID = "external-turn-self-check"
        let question = "Why does the operator exponential become a phase?"

        func request(_ service: ReaderTools, _ method: String,
                     _ arguments: [String: JSONValue] = [:]) throws -> JSONValue {
            guard let result = service.handle(BridgeRequest(method: method, arguments: .object(arguments))).result else {
                throw PaperDeskError.invalid("外部阅读回合自检没有收到 \(method) 的响应。")
            }
            return result
        }

        func event(_ service: ReaderTools, phase: String, turnID: String,
                   client: String = "codex", question: String? = nil, answer: String? = nil) throws -> JSONValue {
            var arguments: [String: JSONValue] = [
                "phase": .string(phase), "turn_id": .string(turnID), "client": .string(client),
                "conversation_id": .string(conversationID),
                "_client_name": .string(client == "codex" ? "Codex" : "OpenCode")
            ]
            if let question { arguments["question"] = .string(question) }
            if let answer { arguments["answer"] = .string(answer) }
            return try request(service, "reading_goal_turn", arguments)
        }

        func body(_ result: JSONValue, _ operation: String) throws -> JSONValue {
            let structured = result["structuredContent"]
            guard result["isError"].boolValue != true, structured != .null else {
                throw PaperDeskError.invalid("外部阅读回合 \(operation) 失败。")
            }
            return structured
        }

        let startedA = try body(event(service, phase: "start", turnID: "turn-a", question: question), "A 启动")
        guard startedA["status"] == .string("started"),
              let snapshotA = startedA["snapshot_id"].stringValue,
              let frozenA = try model.store.readingSnapshot(id: snapshotA),
              frozenA.externalTurn?.archiveKey == snapshotA,
              frozenA.externalTurn?.question == question else {
            throw PaperDeskError.invalid("外部回合启动响应没有返回并持久化精确的 snapshot_id。")
        }
        let startedARetry = try body(event(service, phase: "start", turnID: "turn-a", question: question), "A 重试启动")
        guard startedARetry["status"] == .string("started"),
              startedARetry["snapshot_id"].stringValue == snapshotA else {
            throw PaperDeskError.invalid("相同外部回合重试时没有复用启动收据。")
        }

        let ordinaryCapture = try body(request(service, "capture_reading_state", [
            "_client_name": .string("Codex")
        ]), "普通快照")
        guard let ordinarySnapshotID = ordinaryCapture["snapshot_id"].stringValue,
              ordinarySnapshotID != snapshotA,
              try model.store.readingSnapshot(id: ordinarySnapshotID)?.externalTurn == nil,
              ordinaryCapture["goal_tracking"]["goal_id"] == .string(root.id),
              ordinaryCapture["goal_tracking"]["task_id"] == .null else {
            throw PaperDeskError.invalid("普通 capture_reading_state 错误地猜用了当前外部回合。")
        }

        let missingSnapshotSave = try request(service, "save_discussion", [
            "question": .string(question), "answer": .string("No snapshot should be guessed."),
            "_client_name": .string("Codex")
        ])
        guard missingSnapshotSave["isError"].boolValue == true else {
            throw PaperDeskError.invalid("有活动外部回合时，缺少 snapshot_id 的保存请求仍被接受。")
        }

        model.pauseGoalTracking()
        let explicitCapture = try body(request(service, "capture_reading_state", [
            "turn_snapshot_id": .string(snapshotA), "_client_name": .string("Codex"),
            "previous_discussion_id": .string("stale-conversation")
        ]), "精确回合快照")
        let pausedCapture = try body(request(service, "capture_reading_state"), "暂停期间快照")
        model.selectGoalSession(root)
        guard explicitCapture["snapshot_id"].stringValue == snapshotA,
              explicitCapture["goal_tracking"]["goal_id"] == .string(root.id),
              pausedCapture["goal_tracking"] == .null else {
            throw PaperDeskError.invalid("使用启动收据恢复回合时没有返回同一个 snapshot_id。")
        }
        let wrongTransportCapture = try request(service, "capture_reading_state", [
            "turn_snapshot_id": .string(snapshotA), "_client_name": .string("OpenCode")
        ])
        guard wrongTransportCapture["isError"].boolValue == true else {
            throw PaperDeskError.invalid("不同传输客户端错误地读取了 Codex 的外部回合。")
        }

        let wrongTransportSave = try request(service, "save_discussion", [
            "snapshot_id": .string(snapshotA), "answer": .string("Wrong transport."),
            "_client_name": .string("OpenCode")
        ])
        guard wrongTransportSave["isError"].boolValue == true else {
            throw PaperDeskError.invalid("不同传输客户端错误地省略问题并保存了外部回合。")
        }
        let saveAArguments: [String: JSONValue] = [
            "snapshot_id": .string(snapshotA), "answer": .string("Answer A."),
            "_client_name": .string("Codex")
        ]
        let savedA = try body(request(service, "save_discussion", saveAArguments), "A 保存")
        guard savedA["saved"].boolValue == true,
              let messageA = savedA["message_id"].stringValue,
              let receiptA = savedA["receipt"].stringValue, ReaderTools.isDiscussionReceipt(receiptA),
              !receiptA.contains("Answer A."), receiptA == L(
                "PaperDesk 回执｜ 答复已写入", "PaperDesk receipt | Reply saved") else {
            throw PaperDeskError.invalid("同一传输客户端使用精确快照省略 question 后没有保存。")
        }
        let countAfterA = try model.store.chatSession(paperID: paper.id).messages.count
        guard model.hasUnreadWrite(.discussion, paperID: paper.id) else {
            throw PaperDeskError.invalid("归档后的新答复未提示。")
        }
        model.markWritesAsRead(.discussion, paperID: paper.id)
        let savedARetry = try body(request(service, "save_discussion", saveAArguments), "A 重试保存")
        guard savedARetry["message_id"].stringValue == messageA, savedARetry["receipt"] == .string(receiptA),
              !model.hasUnreadWrite(.discussion, paperID: paper.id),
              try model.store.chatSession(paperID: paper.id).messages.count == countAfterA else {
            throw PaperDeskError.invalid("外部回合保存重试没有保持幂等。")
        }
        let finishedA = try body(event(service, phase: "finish", turnID: "turn-a", answer: receiptA), "A 完成")
        let finishedARetry = try body(event(service, phase: "finish", turnID: "turn-a", answer: receiptA), "A 重试完成")
        guard finishedA["status"] == .string("received"),
              finishedARetry["status"] == .string("received"),
              try model.store.chatSession(paperID: paper.id).messages.count == countAfterA else {
            throw PaperDeskError.invalid("外部回合完成或完成重试没有返回 received。")
        }

        let receiptTurn = try body(event(service, phase: "start", turnID: "receipt-only", question: question), "只有回执的回合启动")
        guard let receiptSnapshotID = receiptTurn["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("缺少用于检验回执归档的阅读快照。")
        }
        let prematureReceipt = try body(event(service, phase: "finish", turnID: "receipt-only", answer: receiptA), "只有回执的回合完成")
        let rejectedReceiptWrite = try request(service, "save_discussion", [
            "snapshot_id": .string(receiptSnapshotID), "answer": .string(receiptA), "_client_name": .string("Codex")
        ])
        guard prematureReceipt["status"] == .string("receipt_only"),
              rejectedReceiptWrite["isError"].boolValue == true,
              !model.hasUnreadWrite(.discussion, paperID: paper.id),
              try model.store.archivedDiscussion(paperID: paper.id, idempotencyKey: receiptSnapshotID) == nil,
              try model.store.chatSession(paperID: paper.id).messages.count == countAfterA else {
            throw PaperDeskError.invalid("外部回执被当成了完整答复。")
        }
        let recovered = try body(request(service, "save_discussion", [
            "snapshot_id": .string(receiptSnapshotID), "answer": .string("Recovered full answer."),
            "_client_name": .string("Codex")
        ]), "回执后补交原答复")
        guard recovered["saved"].boolValue == true,
              try model.store.archivedDiscussion(paperID: paper.id, idempotencyKey: receiptSnapshotID)?.text == "Recovered full answer." else {
            throw PaperDeskError.invalid("外部回执阻止了随后补交完整答复。")
        }

        let startedB = try body(event(service, phase: "start", turnID: "turn-b", question: question), "B 启动")
        guard startedB["status"] == .string("started"),
              let snapshotB = startedB["snapshot_id"].stringValue,
              snapshotB != snapshotA else {
            throw PaperDeskError.invalid("相同问题的不同 turn_id 没有生成独立阅读回合。")
        }
        let startedBRetry = try body(event(service, phase: "start", turnID: "turn-b", question: question), "B 重试启动")
        guard startedBRetry["snapshot_id"].stringValue == snapshotB else {
            throw PaperDeskError.invalid("第二个外部回合重试时没有复用自己的启动收据。")
        }
        let finishedB = try body(event(service, phase: "finish", turnID: "turn-b", answer: "Answer B."), "B 完成")
        let finishedBRetry = try body(event(service, phase: "finish", turnID: "turn-b", answer: "Answer B."), "B 重试完成")
        guard finishedB["status"] == .string("received"),
              finishedBRetry["status"] == .string("received"),
              model.hasUnreadWrite(.discussion, paperID: paper.id) else {
            throw PaperDeskError.invalid("第二个外部回合完成重试没有返回 received。")
        }
        let answerTexts = try model.store.chatSession(paperID: paper.id).messages
            .filter { $0.role == .assistant }
            .map(\.text)
        guard answerTexts.filter({ $0 == "Answer A." }).count == 1,
              answerTexts.filter({ $0 == "Answer B." }).count == 1 else {
            throw PaperDeskError.invalid("相同问题的不同外部回合没有各自保留唯一答案。")
        }

        let startedCancel = try body(event(service, phase: "start", turnID: "turn-cancel", question: question), "取消回合启动")
        guard let cancelSnapshotID = startedCancel["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("取消回合缺少启动收据。")
        }
        let restoredModel = try AppModel(store: LibraryStore(rootURL: model.store.rootURL), preferences: preferences)
        let restoredService = ReaderTools(model: restoredModel, boundPaperID: paper.id, boundDocumentHash: paper.fileHash)
        let cancelled = try body(event(restoredService, phase: "cancel", turnID: "turn-cancel"), "跨重启取消")
        let cancelledRetry = try body(event(restoredService, phase: "cancel", turnID: "turn-cancel"), "取消重试")
        guard cancelled["status"] == .string("cancelled"),
              cancelledRetry["status"] == .string("received"),
              try restoredModel.store.externalReadingTurnIsComplete(cancelSnapshotID) else {
            throw PaperDeskError.invalid("外部回合取消没有写入可跨重启复用的收据。")
        }
        let lateFinish = try body(event(service, phase: "finish", turnID: "turn-cancel", answer: "Cancelled answer."), "取消后完成")
        guard lateFinish["status"] == .string("received"),
              try model.store.chatSession(paperID: paper.id).messages.filter({ $0.text == "Cancelled answer." }).isEmpty else {
            throw PaperDeskError.invalid("取消后的迟到完成错误地归档了答案。")
        }
        let explicitQuestion = "请把这个问题作为子目标：理解指数算符。"
        let fallbackStart = try body(event(service, phase: "start", turnID: "goal-fallback",
                                           client: "opencode", question: explicitQuestion), "目标草案回合启动")
        let fallbackFinish = try body(event(service, phase: "finish", turnID: "goal-fallback", client: "opencode",
                                            answer: "Use the eigenbasis of the operator."), "目标草案回合完成")
        guard let fallbackID = fallbackStart["snapshot_id"].stringValue,
              fallbackFinish["status"] == .string("received"),
              let root = model.activeGoalSession,
              let draft = model.pendingChildReadingProposals(goalID: root.id).first(where: { $0.id == fallbackID }),
              draft.options.first?.title == "理解指数算符。" else {
            throw PaperDeskError.invalid("外部阅读回合完成后未补齐明确请求的子目标草案。")
        }
        print("PASS: external turn receipts isolate capture/save, preserve distinct retries, and persist cancellation across restart")
    }

    static func serveProjectCheck(at directory: URL) throws {
        let (model, paper) = try projectFixture(at: directory)
        let connector = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("paperdesk-mcp")
        let project = try CodexPaperProject.create(paper: paper, library: model.store.rootURL, connector: connector)
        let service = ReaderTools(model: model)
        let server = LocalBridgeServer(socketURL: LibraryPaths.socket(root: model.store.rootURL)) { request in
            await service.handleWithProgress(request)
        }
        try server.start()
        defer { server.stop() }
        print(project.path)
        fflush(stdout)
        RunLoop.main.run()
    }

    static func checkReferenceRendering() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/pdr-" + String(UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, paper) = try projectFixture(at: directory)
        model.clearSelections()
        model.scope = .document
        let bibliography = [
            PaperReferenceDraft(label: "7", entryIndex: 0, authors: "Smith, J.", firstAuthor: "Smith",
                                title: "A verified earlier result", year: 2020, venue: "Journal of Examples",
                                doi: nil, arxivID: nil, url: nil, rawText: "[7] Smith, J. (2020). A verified earlier result.",
                                pageIndex: 1, pageLabel: "2", fingerprint: "self-check-reference-7"),
            PaperReferenceDraft(label: "8", entryIndex: 1, authors: "Doe, A.", firstAuthor: "Doe",
                                title: "A second result", year: 2021, venue: "Journal of Examples",
                                doi: nil, arxivID: nil, url: nil, rawText: "[8] Doe, A. (2021). A second result.",
                                pageIndex: 1, pageLabel: "2", fingerprint: "self-check-reference-8")
        ]
        try model.store.replacePDFBibliography(paperID: paper.id, entries: bibliography,
                                                headingPageIndex: 1, parserVersion: PaperReferenceParser.version)
        model.refreshReferences()
        let groupedReferences = PaperReferenceMentions.snapshots(
            in: "Prior work [7, 8] and [7–8] support the setup. Array a[8] and code `[7]` remain ordinary text.",
            references: model.references)
        guard Set(groupedReferences.map(\.label)) == Set(["7", "8"]) else {
            throw PaperDeskError.invalid("合并参考文献编号或代码中的方括号识别有误。")
        }
        let reader = ReaderTools(model: model)
        func call(_ method: String, _ arguments: [String: JSONValue] = [:]) throws -> JSONValue {
            let result = reader.handle(BridgeRequest(method: method, arguments: .object(arguments))).result
            guard result?["isError"].boolValue == false, let body = result?["structuredContent"] else {
                throw PaperDeskError.invalid("引用自检调用失败：\(method)")
            }
            return body
        }
        func preflight(_ tool: String, _ arguments: JSONValue) throws -> Bool {
            try call("validate_write", ["tool": .string(tool), "arguments": arguments])["valid"].boolValue == true
        }
        let referenceFields: [String: JSONValue] = [
            "reference_id": .string("reference"), "authors": .string("Example, A."),
            "title": .string("Synthetic result"), "year": .number(2020)
        ]
        var evidenceFields = referenceFields
        evidenceFields["doi"] = .string("10.1000/182")
        let citationFields: [String: JSONValue] = ["snapshot_id": .string("test-snapshot")]
        var locatedCitationFields = citationFields
        locatedCitationFields["selection_context_id"] = .string("context")
        guard try !preflight("save_discussion", .object(["answer": .string(" \t\n")])),
              try !preflight("capture_reading_state", .string("wrong form")),
              try !preflight("verify_reference", .object(referenceFields)),
              try preflight("verify_reference", .object(evidenceFields)),
              try !preflight("cite_passage", .object(citationFields)),
              try preflight("cite_passage", .object(locatedCitationFields)) else {
            throw PaperDeskError.invalid("外部写入预检没有准确识别空白回答、参数类型、参考文献标识或引用位置。")
        }
        let input = "公式 $x_1$ 中，原文写道“Let H be a Hermitian operator”，并引用文献 [7]。\n另有 10.1000/182。\n“这段虚构文字不能生成标记”。\n源码样例 `“这条代码里的假引文不能生成标记”`。\n文献 [999] 尚未匹配。"
        guard let snapshotID = try call("capture_reading_state")["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("缺少引用自检快照。")
        }
        var arguments: [String: JSONValue] = [
            "snapshot_id": .string(snapshotID), "question": .string("请对照原文。"), "answer": .string(input),
            "source_context_ids": .array([]), "idempotency_key": .string("reference-rendering")
        ]
        let saved = try call("save_discussion", arguments)
        let expected = input
            .replacingOccurrences(of: "operator”", with: "operator”⟦1⟧")
            .replacingOccurrences(of: "10.1000/182", with: "[10.1000/182](https://doi.org/10.1000/182)")
        guard saved["rendered_answer"].stringValue == expected,
              saved["receipt"].stringValue?.contains(L("已标注原文 1 处", "1 source mark saved")) == true,
              saved["receipt"].stringValue?.contains(L("引用提示", "citation notice")) == true,
              let message = model.discussion.last, message.text == expected,
              message.citations?.count == 1,
              message.referencedWorks?.map(\.label) == ["7"],
              message.referencedWorks?.first?.title == "A verified earlier result",
              message.citationWarnings?.contains(where: { $0.contains("[999]") }) == true else {
            throw PaperDeskError.invalid("引用渲染改变了正文或没有补齐可验证的引用。")
        }
        let savedMessageID = message.id
        model.showAllCitations(for: message)
        guard model.activeCitationMarks.contains(where: { $0.regions.contains { $0.pageIndex == 0 } }),
              try model.store.snapshotCitations(snapshotID: snapshotID).count == 1 else {
            throw PaperDeskError.invalid("引用渲染没有保存跨页位置。")
        }
        try model.store.replacePDFBibliography(paperID: paper.id,
                                                entries: [PaperReferenceDraft(label: "7", entryIndex: 0,
                                                                               authors: "Other, A.", firstAuthor: "Other",
                                                                               title: "A changed directory entry", year: 2030,
                                                                               venue: nil, doi: nil, arxivID: nil, url: nil,
                                                                               rawText: "[7] Other, A. (2030). A changed directory entry.",
                                                                               pageIndex: 1, pageLabel: "2", fingerprint: "self-check-reference-7-updated")],
                                                headingPageIndex: 1, parserVersion: PaperReferenceParser.version)
        model.refreshReferences()
        guard model.discussion.first(where: { $0.id == savedMessageID })?.referencedWorks?.first?.title == "A verified earlier result" else {
            throw PaperDeskError.invalid("重建目录后，旧回答的参考文献链接发生变化。")
        }
        let replayedOriginal = try call("save_discussion", arguments)
        guard replayedOriginal["saved"].boolValue == true,
              replayedOriginal["message_id"].stringValue == savedMessageID,
              replayedOriginal["citation_context_ids"].arrayValue?.compactMap(\.stringValue)
                  == message.citations?.map(\.contextID),
              model.discussion.filter({ $0.id == savedMessageID }).count == 1 else {
            throw PaperDeskError.invalid("成功的引用归档重试没有复用原回答和原引用。")
        }
        arguments["render_references"] = .bool(false)
        arguments["idempotency_key"] = .string("reference-rendering-disabled")
        guard try call("save_discussion", arguments)["rendered_answer"] == .null,
              model.discussion.last?.text == input,
              model.discussion.last?.referencedWorks?.isEmpty == true,
              model.scope(forPaperID: paper.id) == .document else {
            throw PaperDeskError.invalid("关闭引用渲染后仍修改了答案。")
        }
        var longAnswerArguments = arguments
        longAnswerArguments["render_references"] = .bool(true)
        longAnswerArguments["answer"] = .string("第一段说明一个结果。\n\n第二段解释这个结果。\n\n第三段继续讨论条件。")
        longAnswerArguments["idempotency_key"] = .string("long-answer-without-citations")
        let longAnswer = try call("save_discussion", longAnswerArguments)
        guard longAnswer["citation_warnings"].arrayValue?.isEmpty == true,
              model.discussion.last?.citationWarnings?.isEmpty != false else {
            throw PaperDeskError.invalid("仅因回答较长而错误提示漏标。")
        }

        model.clearSelections()
        guard let document = model.document,
              let firstPassage = document.findString("Let H be a Hermitian operator", withOptions: []).first,
              let secondPassage = document.findString("For a time-independent Hamiltonian", withOptions: []).first else {
            throw PaperDeskError.invalid("无法准备正文引用顺序测试。")
        }
        model.captureSelection(firstPassage, document: document)
        model.captureSelection(secondPassage, document: document)
        guard let orderSnapshotID = try call("capture_reading_state")["snapshot_id"].stringValue,
              let snapshot = try model.store.readingSnapshot(id: orderSnapshotID),
              snapshot.state.selections.count == 2 else {
            throw PaperDeskError.invalid("正文引用顺序测试缺少两处选区。")
        }
        var orderCitations: [[String: JSONValue]] = []
        for selection in snapshot.state.selections {
            let created = try call("cite_passage", ["snapshot_id": .string(orderSnapshotID),
                                                       "selection_context_id": .string(selection.id)])
            guard let contextID = created["citation_id"].stringValue,
                  let label = created["label"].stringValue else {
                throw PaperDeskError.invalid("无法创建正文引用顺序测试出处。")
            }
            orderCitations.append(["context_id": .string(contextID), "label": .string(label)])
        }
        let outOfOrderAnswer = "先解释第二处原文⟦2⟧，再回到第一处原文⟦1⟧。"
        let normalizedOrder = try call("save_discussion", [
            "snapshot_id": .string(orderSnapshotID), "question": .string("检查引用编号顺序。"),
            "answer": .string(outOfOrderAnswer), "source_context_ids": .array([]),
            "citations": .array(orderCitations.map(JSONValue.object)),
            "idempotency_key": .string("citation-order-normalization")
        ])
        let expectedOrder = "先解释第二处原文⟦1⟧，再回到第一处原文⟦2⟧。"
        guard normalizedOrder["rendered_answer"].stringValue == expectedOrder,
              model.discussion.last?.citations?.map(\.label) == ["1", "2"],
              model.discussion.last?.citationWarnings?.contains(where: { $0.contains("正文首次出现顺序") }) == true else {
            throw PaperDeskError.invalid("正文引用没有按首次出现顺序整理并提示核对。")
        }

        // An anchor may intentionally use a provisional label that differs
        // from the physical citation number already registered on the
        // snapshot. Only the marked claim should resolve to that anchor; a
        // trailing marker without an anchor stays plain text with a warning.
        guard let secondSelection = snapshot.state.selections.dropFirst().first else {
            throw PaperDeskError.invalid("缺少第二处正文选区。")
        }
        let provisionalAnchor = try call("save_discussion", [
            "snapshot_id": .string(orderSnapshotID),
            "question": .string("检查一次性锚点的临时编号。"),
            "answer": .string("正确⟦1⟧ 未知⟦2⟧"),
            "citation_anchors": .array([
                .object([
                    "selection_context_id": .string(secondSelection.id),
                    "label": .string("1")
                ])
            ]),
            "idempotency_key": .string("citation-anchor-provisional-\(UUID().uuidString)")
        ])
        guard provisionalAnchor["saved"].boolValue == true,
              model.discussion.last?.text == "正确⟦1⟧ 未知⟦2⟧",
              model.discussion.last?.citations?.map(\.contextID) == [secondSelection.id],
              model.discussion.last?.citations?.map(\.label) == ["1"],
              model.discussion.last?.citationWarnings?.contains(where: { $0.contains("⟦2⟧") }) == true else {
            throw PaperDeskError.invalid("一次性锚点的临时编号错误地关联了其他正文标记。")
        }

        // Resolving a multi-anchor save is all-or-nothing. The first anchor
        // is valid, but the second one cannot be found; a rejected request
        // must not leave the first citation registered on the snapshot.
        model.clearSelections()
        guard let atomicSnapshotID = try call("capture_reading_state")["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("缺少多锚点原子性测试快照。")
        }
        let citationsBeforeRejectedSave = try model.store.snapshotCitations(snapshotID: atomicSnapshotID)
        let contextDirectory = model.store.rootURL.appendingPathComponent("contexts")
        let imagesBeforeRejectedSave = try Set(FileManager.default.contentsOfDirectory(atPath: contextDirectory.path))
        let rejectedAnchors: [String: JSONValue] = [
            "snapshot_id": .string(atomicSnapshotID),
            "question": .string("检查多锚点保存的原子性。"),
            "answer": .string("原子性测试 ⟦1⟧ 与 ⟦2⟧。"),
            "citation_anchors": .array([
                .object([
                    "document_hash": .string(paper.fileHash),
                    "page_index": .number(0),
                    "region": .object(["x": .number(24), "y": .number(24), "width": .number(40), "height": .number(24)])
                ]),
                .object([
                    "document_hash": .string(paper.fileHash),
                    "page_index": .number(0),
                    "quote": .string("This sentence is not present in the fixture PDF.")
                ])
            ]),
            "idempotency_key": .string("citation-anchors-atomic-\(UUID().uuidString)")
        ]
        let rejectedSave = reader.handle(BridgeRequest(method: "save_discussion",
                                                        arguments: .object(rejectedAnchors))).result
        guard rejectedSave?["isError"].boolValue == true,
              rejectedSave?["content"].arrayValue?.first?["text"].stringValue?.contains("第 2 处") == true,
              try model.store.snapshotCitations(snapshotID: atomicSnapshotID) == citationsBeforeRejectedSave,
              try Set(FileManager.default.contentsOfDirectory(atPath: contextDirectory.path)) == imagesBeforeRejectedSave else {
            throw PaperDeskError.invalid("被拒绝的多锚点保存留下了部分引用。")
        }

        model.clearSelections()
        guard let capacitySnapshotID = try call("capture_reading_state")["snapshot_id"].stringValue else {
            throw PaperDeskError.invalid("缺少 32 处引用上限测试快照。")
        }
        var capacityCitations: [[String: JSONValue]] = []
        for index in 0..<32 {
            let region: JSONValue = .object([
                "x": .number(24), "y": .number(Double(24 + index * 12)),
                "width": .number(8), "height": .number(8)
            ])
            let created = try call("cite_passage", ["snapshot_id": .string(capacitySnapshotID),
                                                       "page_index": .number(0), "region": region])
            guard let contextID = created["citation_id"].stringValue,
                  let label = created["label"].stringValue else {
                throw PaperDeskError.invalid("无法建立第 \(index + 1) 个测试出处。")
            }
            capacityCitations.append(["context_id": .string(contextID), "label": .string(label)])
        }
        let overflowRequest = BridgeRequest(method: "cite_passage", arguments: .object([
            "snapshot_id": .string(capacitySnapshotID), "page_index": .number(0),
            "region": .object(["x": .number(24), "y": .number(420), "width": .number(8), "height": .number(8)])
        ]))
        guard reader.handle(overflowRequest).result?["isError"].boolValue == true else {
            throw PaperDeskError.invalid("第 33 处原文引用没有遵守容量限制。")
        }
        let capacityAnswer = (1...32).map { "结论 \($0)⟦\($0)⟧" }.joined(separator: "，")
        _ = try call("save_discussion", [
            "snapshot_id": .string(capacitySnapshotID), "question": .string("检查长回答引用上限。"),
            "answer": .string(capacityAnswer), "source_context_ids": .array([]),
            "citations": .array(capacityCitations.map { JSONValue.object($0) }),
            "idempotency_key": .string("citation-capacity-32")
        ])
        guard model.discussion.last?.citations?.count == 32 else {
            throw PaperDeskError.invalid("32 处可跳转原文不能完整归档。")
        }
        print("PASS: mixed citations remain linked, warnings persist, history stays fixed, footnotes follow text order, and 32 source marks save")
    }

    static func checkLiveQuestion(clientID: String) async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/pdl-" + String(UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, paper) = try projectFixture(at: directory)
        model.scope = .document
        model.clearSelections()
        try model.prepareQuestionProject()
        let service = ReaderTools(model: model)
        let server = LocalBridgeServer(socketURL: LibraryPaths.socket(root: model.store.rootURL)) { request in
            await service.handleWithProgress(request)
        }
        try server.start()
        defer { server.stop() }
        model.bridgeConnected = true
        model.recordClientConnection(connectionID: "live-check", paperID: paper.id, documentHash: paper.fileHash,
                                     clientName: clientID, clientVersion: nil)
        guard let target = try model.questionTargets().choices.first(where: { $0.clientID == clientID }) else {
            throw PaperDeskError.missing("无法启动指定的测试客户端。")
        }
        let start = Date()
        var previous: PaperQuestionStage?
        let observer = model.questions.$progressByPaperID.sink { values in
            if let stage = values[paper.id]?.stage, stage != previous {
                previous = stage
                print(String(format: "%.2fs", Date().timeIntervalSince(start)), stage)
                fflush(stdout)
            }
        }
        defer { observer.cancel() }
        guard model.questions.send("This is a synthetic PDF test. Read PDF page 1 (index 0), even if the reader is on page 2. Quote the short passage ‘Let H be a Hermitian operator’ exactly, use cite_passage to make the reader highlight it, and attach the returned citation when saving the answer. One sentence only.", to: target, in: model) else {
            throw PaperDeskError.invalid(model.questions.errors[paper.id] ?? "未能发送测试。")
        }
        let end = start.addingTimeInterval(180)
        while model.questions.runningPaperIDs.contains(paper.id), Date() < end {
            try await Task.sleep(for: .milliseconds(100))
        }
        if model.questions.runningPaperIDs.contains(paper.id) {
            model.questions.cancel(paperID: paper.id)
            throw PaperDeskError.invalid("客户端测试超时。")
        }
        if let error = model.questions.errors[paper.id] { throw PaperDeskError.invalid(error) }
        guard let answer = model.discussion.last, answer.role == .assistant,
              answer.citations?.first != nil else {
            throw PaperDeskError.invalid(model.questions.errors[paper.id] ?? "客户端回答未带有已保存的原文高亮。")
        }
        model.showAllCitations(for: answer)
        guard model.activeCitationMarks.contains(where: { $0.regions.contains { $0.pageIndex == 0 } }) else {
            throw PaperDeskError.invalid("阅读器没有取得跨页高亮位置。")
        }
        print("PASS: \(clientID) saved a verified cross-page PDF highlight")
    }

    static func checkFloatingQuestion() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["PAPERDESK_QUESTION_TEST_CLIENTS"],
              let fixtureDirectory = QuestionClientRegistry.adapter(id: "codex")?.executableURL()?.deletingLastPathComponent(),
              fixtureDirectory.path == URL(fileURLWithPath: fixture).standardizedFileURL.path,
              QuestionClientRegistry.adapter(id: "opencode")?.executableURL()?.deletingLastPathComponent().path == fixtureDirectory.path else {
            throw PaperDeskError.invalid("悬浮提问检查需要临时客户端，避免调用实际模型。")
        }
        let directory = URL(fileURLWithPath: "/private/tmp/pdq-" + String(UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, paper) = try projectFixture(at: directory)
        try model.prepareQuestionProject()
        let noConnections = try model.questionTargets()
        guard noConnections.choices.isEmpty, noConnections.active == nil, noConnections.hasProject else {
            throw PaperDeskError.invalid("没有 MCP 连接时仍然提供了发送目标。")
        }
        // Synthetic clients do not run the real paperdesk-mcp child, so mark
        // both harnesses as connected through MCP explicitly.
        func markConnected() {
            model.recordClientConnection(connectionID: "selfcheck-codex", paperID: paper.id,
                                         documentHash: paper.fileHash, clientName: "codex-mcp-client",
                                         clientVersion: "selfcheck")
            model.recordClientConnection(connectionID: "selfcheck-opencode", paperID: paper.id,
                                         documentHash: paper.fileHash, clientName: "opencode",
                                         clientVersion: "selfcheck")
        }
        // An unknown harness should appear in the status list but never become
        // a send target until it registers an adapter.
        model.recordClientConnection(connectionID: "selfcheck-unknown", paperID: paper.id,
                                     documentHash: paper.fileHash, clientName: "future-harness",
                                     clientVersion: "0.1")
        markConnected()
        let service = ReaderTools(model: model)
        let server = LocalBridgeServer(socketURL: LibraryPaths.socket(root: model.store.rootURL)) { request in
            await service.handleWithProgress(request)
        }
        try server.start()
        defer { server.stop() }
        model.bridgeConnected = true

        func waitForReply() async throws {
            let deadline = Date().addingTimeInterval(12)
            while model.questions.runningPaperIDs.contains(paper.id), Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            if let progress = model.questions.progressByPaperID[paper.id] {
                throw PaperDeskError.invalid("合成客户端没有及时回答（\(progress.title) · \(model.questions.drafts[paper.id] ?? "无草稿")）。")
            }
        }

        let originalIDs = model.activeSelections.map(\.id)
        guard model.createGoalSession(title: "Explain the evolution of an energy eigenstate"),
              let firstGoal = model.activeGoalLink else {
            throw PaperDeskError.invalid("无法创建提问自检目标。")
        }
        let initial = try model.questionTargets()
        var stages: [PaperQuestionStage] = []
        let observation = model.questions.$progressByPaperID.sink { values in
            guard let stage = values[paper.id]?.stage, stages.last != stage else { return }
            stages.append(stage)
        }
        defer { observation.cancel() }
        let waitingQuestion = "First frozen question"
        guard let waitingTarget = initial.choices.first(where: { $0.clientID == "codex" && !$0.isKnownConversation }),
              model.questions.send(waitingQuestion, to: waitingTarget, in: model) else {
            throw PaperDeskError.invalid("无法启动等待中的 Codex 自检请求。")
        }
        let waitingFile = fixtureDirectory.appendingPathComponent("codex-waiting")
        let startDeadline = Date().addingTimeInterval(3)
        while (!FileManager.default.fileExists(atPath: waitingFile.path) || stages.last != .generatingAnswer),
              Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard FileManager.default.fileExists(atPath: waitingFile.path),
              model.questions.runningPaperIDs.contains(paper.id),
              stages == [.checkingConnection, .connectingClient, .waitingForAnswer, .generatingAnswer] else {
            throw PaperDeskError.invalid(model.questions.errors[paper.id] ?? "合成 Codex 客户端阶段不正确 \(stages)。")
        }
        model.questions.cancel(paperID: paper.id)
        guard !model.questions.runningPaperIDs.contains(paper.id),
              model.questions.progressByPaperID[paper.id] == nil,
              let retryDraft = model.questions.drafts[paper.id], retryDraft == waitingQuestion,
              model.discussion.isEmpty else {
            throw PaperDeskError.invalid("停止等待后没有解锁发送、保留草稿或保持对话记录。")
        }
        stages.removeAll()
        guard initial.active == nil,
              initial.connectedClients.contains(where: { $0.clientName == "future-harness" && $0.clientID == nil }),
              initial.choices.allSatisfy({ ["codex", "opencode"].contains($0.clientID) }),
              let create = initial.choices.first(where: { $0.clientID == "opencode" && !$0.isKnownConversation }),
              model.questions.send(retryDraft, to: create, in: model) else {
            throw PaperDeskError.invalid("没有找到合成 OpenCode 客户端或无法新建对话。")
        }
        model.clearSelections()
        model.navigate(pageIndex: 2)
        model.pauseGoalTracking()
        try await waitForReply()
        let titleDeadline = Date().addingTimeInterval(5)
        while ConversationGrouping.group(model.discussion).first?.title != "OpenCode session title", Date() < titleDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard FileManager.default.fileExists(atPath: fixtureDirectory.appendingPathComponent("codex-stopped").path) else {
            throw PaperDeskError.invalid("切换客户端后，已停止的 Codex 请求仍在运行。")
        }
        guard model.questions.errors[paper.id] == nil, model.activeReadingConversationID == nil,
              model.questions.progressByPaperID[paper.id] == nil,
              stages.first == .checkingConnection, stages.contains(.connectingClient),
              stages.contains(.readingPaper), stages.contains(.markingSources),
              stages.contains(.savingAnswer), stages.contains(.finishing),
              let conversation = model.questions.completedConversationIDs[paper.id],
              let archived = model.discussion.last, let snapshot = archived.readingSnapshotID,
              let frozen = try model.store.readingSnapshot(id: snapshot), frozen.state.selections.map(\.id) == originalIDs,
              frozen.goalLink == firstGoal, model.goalLink(for: archived) == firstGoal,
              model.discussion.first?.text == "First frozen question", archived.text == "First answer ⟦1⟧.",
              archived.citations?.map(\.label) == ["1"] else {
            throw PaperDeskError.invalid(model.questions.errors[paper.id] ?? "首轮提问的快照、归档或完成状态有误。")
        }

        model.activeReadingConversationID = conversation
        if let goal = model.goalSessions.first { model.selectGoalSession(goal) }
        model.includeActiveGoalInNextQuestion = false
        markConnected()
        guard let continuation = try model.questionTargets().active,
              continuation.externalSessionID == "ses_paperdesk_fixture", continuation.clientID == "opencode",
              model.questions.send("Follow-up question", to: continuation, in: model) else {
            throw PaperDeskError.invalid("已有外部会话没有被选为续问目标。")
        }
        try await waitForReply()
        let groups = ConversationGrouping.group(model.discussion)
        guard model.questions.errors[paper.id] == nil, groups.count == 1, groups[0].turnCount == 2,
              groups[0].title == "OpenCode session title", groups[0].messages.last?.text == "Follow-up answer",
              groups[0].messages.last.flatMap({ model.goalLink(for: $0) }) == nil,
              model.includeActiveGoalInNextQuestion,
              model.activeReadingConversationID == conversation else {
            throw PaperDeskError.invalid(model.questions.errors[paper.id] ?? "续问没有归入原对话。")
        }

        guard model.questions.send("Failed question", to: continuation, in: model) else {
            throw PaperDeskError.invalid("无法启动失败恢复自检。")
        }
        try await waitForReply()
        guard model.questions.errors[paper.id] != nil, model.questions.drafts[paper.id] == "Failed question",
              ConversationGrouping.group(model.discussion).first?.turnCount == 2 else {
            throw PaperDeskError.invalid("外部客户端失败后丢失了草稿或增加了空问答。")
        }

        let nativeLegacySessionID = "018fcc03-c390-7c5b-8d0f-a952e9c104f3"
        var history = try model.store.chatSession(paperID: paper.id)
        let legacyQuestionID = UUID().uuidString
        history.messages += [
            PaperChatMessage(id: legacyQuestionID, role: .user, text: "Legacy Codex question",
                             origin: RecordOrigin(clientName: "Codex")),
            PaperChatMessage(role: .assistant, text: "Legacy Codex answer",
                             origin: RecordOrigin(clientName: "Codex"))
        ]
        try model.store.saveChatSession(history, paperID: paper.id)
        model.refreshDiscussion()
        let legacyRecordID = "legacy:" + legacyQuestionID
        model.activeReadingConversationID = legacyRecordID
        guard let legacy = try model.questionTargets().active,
              legacy.readingRecordID == legacyRecordID, legacy.needsManualSessionBinding,
              legacy.legacyMessageIDs.count == 2,
              model.questions.send("Legacy Codex continuation", to: legacy.bindingSession(nativeLegacySessionID), in: model) else {
            throw PaperDeskError.invalid("无法选择需要显式会话编号的旧 Codex 记录。")
        }
        try await waitForReply()
        let promotedID = "conversation:" + (legacy.conversationID ?? "")
        let promoted = ConversationGrouping.group(model.discussion).first { $0.id == promotedID }
        guard model.questions.errors[paper.id] == nil, model.activeReadingConversationID == promotedID,
              promoted?.title == "Legacy Codex title", promoted?.turnCount == 2, promoted?.messages.count == 4,
              try model.store.questionBinding(backend: "codex", externalSessionID: nativeLegacySessionID)?.conversationID == legacy.conversationID else {
            throw PaperDeskError.invalid(model.questions.errors[paper.id] ?? "旧 Codex 对话未按显式会话编号绑定并合并历史。")
        }

        model.activeReadingConversationID = nil
        guard let document = model.document,
              let selection = document.findString("Let H be a Hermitian operator", withOptions: [.literal]).first else {
            throw PaperDeskError.invalid("未找到 Codex 的引用自检选区。")
        }
        model.captureSelection(selection, document: document)
        markConnected()
        let newTargets = try model.questionTargets()
        guard newTargets.active == nil,
              let codex = newTargets.choices.first(where: { $0.clientID == "codex" && !$0.isKnownConversation }),
              model.questions.send("Separate Codex question", to: codex, in: model) else {
            throw PaperDeskError.invalid("结束续问后没有显示 Codex 的新对话目标。")
        }
        try await waitForReply()
        let reopened = try LibraryStore(rootURL: model.store.rootURL)
        let bindings = try reopened.questionBindings(paperID: paper.id)
        guard model.questions.errors[paper.id] == nil, Set(bindings.map(\.backend)) == ["codex", "opencode"],
              let answer = model.discussion.last, answer.text == "Codex answer ⟦1⟧",
              answer.citations?.map(\.label) == ["1"],
              answer.origin?.clientSourceLabel == "Codex",
              ConversationGrouping.group(model.discussion).count == 3 else {
            throw PaperDeskError.invalid(model.questions.errors[paper.id] ?? "新对话与原会话的客户端绑定串组了。")
        }

        try "Renamed in OpenCode".write(to: fixtureDirectory.appendingPathComponent("opencode-title"), atomically: true, encoding: .utf8)
        let index = fixtureDirectory.appendingPathComponent("session_index.jsonl")
        let existingIndex = try String(contentsOf: index, encoding: .utf8)
        try (existingIndex + """
        {"id":"018fcc03-c390-7c5b-8d0f-a952e9c104f4","thread_name":"Renamed in Codex"}

        """).write(to: index, atomically: true, encoding: .utf8)
        model.refreshExternalConversationTitles()
        let expectedTitles: Set<String> = ["Legacy Codex title", "Renamed in Codex", "Renamed in OpenCode"]
        let deadline = Date().addingTimeInterval(5)
        while Set(ConversationGrouping.group(model.discussion).map(\.title)) != expectedTitles, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard Set(ConversationGrouping.group(model.discussion).map(\.title)) == expectedTitles,
              Set(ConversationGrouping.group(try reopened.chatSession(paperID: paper.id).messages).map(\.title)) == expectedTitles else {
            throw PaperDeskError.invalid("外部改名没有按会话同步到阅读记录。")
        }
        print("PASS: floating questions report live phases, clear them on cancellation and completion, and preserve snapshots, archives and drafts")
        try await checkRecursiveGoalPlanning()
        try await checkCrossPaperGoalPlanning(fixtureDirectory: fixtureDirectory)
        try await checkReferenceImport()
    }

    private static func writeTextFixturePDF(_ lines: [String], at url: URL) throws {
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &page, nil) else {
            throw PaperDeskError.invalid("无法创建测试 PDF。")
        }
        context.beginPDFPage(nil)
        for (index, line) in lines.enumerated() {
            let attributed = NSAttributedString(string: line, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            context.textPosition = CGPoint(x: 42, y: CGFloat(740 - 28 * index))
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        }
        context.endPDFPage()
        context.closePDF()
    }

    private static func checkCrossPaperGoalPlanning(fixtureDirectory: URL) async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/pdg-cross-" + String(UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, target) = try projectFixture(at: directory)
        let sourceURL = directory.appendingPathComponent("Cross-paper appendix.pdf")
        let selected = "The appendix defines the external calibration condition."
        let unshared = "A second marked paragraph stays unshared."
        try writeTextFixturePDF(["Cross-paper appendix", selected, unshared,
                                 "An unrelated paragraph must remain private."], at: sourceURL)
        let source = try model.store.importPDF(from: sourceURL, title: "Cross-paper appendix", pageCount: 1)
        model.openPaper(source)
        guard let document = model.document else { throw PaperDeskError.missing("Missing cross-paper fixture PDF.") }
        for text in [selected, unshared] {
            guard let selection = document.findString(text, withOptions: []).first else {
                throw PaperDeskError.missing("Missing cross-paper fixture selection.")
            }
            model.captureSelection(selection, document: document)
        }
        model.openPaper(target)
        try model.saveReadingMotivationDraft("Cross-paper attachment integration fixture referencing the appendix.", paper: target)
        let candidates = try model.attachedGoalExcerptCandidates(from: source, to: target)
        guard candidates.count == 2, let excerpt = candidates.first(where: { $0.text == selected }) else {
            throw PaperDeskError.invalid("Goal attachment did not offer the saved source selections.")
        }

        let modeURL = fixtureDirectory.appendingPathComponent("cross-paper-mode")
        let seenURL = fixtureDirectory.appendingPathComponent("cross-paper-prompt-seen")
        func setMode(_ mode: String) throws {
            try? FileManager.default.removeItem(at: seenURL)
            try mode.write(to: modeURL, atomically: true, encoding: .utf8)
        }
        func awaitPlan() async throws {
            let until = Date().addingTimeInterval(7)
            while model.readingGoalPlanning, Date() < until { try await Task.sleep(for: .milliseconds(40)) }
            guard !model.readingGoalPlanning else { throw PaperDeskError.invalid("Cross-paper planner did not stop.") }
        }

        try setMode("none")
        model.generateFinalReadingTask()
        try await awaitPlan()
        guard let initial = model.pendingFinalReadingTask(paperID: target.id),
              try String(contentsOf: seenURL, encoding: .utf8) == "none" else {
            throw PaperDeskError.invalid("Mentioning a paper without an attachment must not share it.")
        }
        try model.attachGoalExcerpt(excerpt, to: target)
        try model.attachGoalExcerpt(excerpt, to: target)
        guard try model.resolveGoalExcerpts(for: target).map(\.id) == [excerpt.id],
              try model.resolveGoalExcerpts(for: source).isEmpty,
              let grants = model.readingGoalExcerptGrants[target.id], grants.targetDocumentHash == target.fileHash else {
            throw PaperDeskError.invalid("The attachment was duplicated or leaked to another destination.")
        }
        model.readingGoalExcerptGrants[target.id] = CrossPaperGoalExcerptGrants(targetDocumentHash: "older-target-pdf",
                                                                              excerpts: grants.excerpts)
        let staleGrants = try? model.resolveGoalExcerpts(for: target)
        model.readingGoalExcerptGrants[target.id] = grants
        guard staleGrants == nil else {
            throw PaperDeskError.invalid("A grant from an old target PDF version still permits sharing.")
        }
        let reader = ReaderTools(model: model, boundPaperID: target.id, boundDocumentHash: target.fileHash)
        let outsidePages = reader.handle(BridgeRequest(method: "read_pages", arguments: .object([
            "paper_id": .string(source.id), "page_indices": .array([.number(0)])])))
        let outsideSelection = reader.handle(BridgeRequest(method: "get_context", arguments: .object([
            "context_id": .string(excerpt.id)])))
        guard outsidePages.result?["isError"].boolValue == true, outsideSelection.result?["isError"].boolValue == true else {
            throw PaperDeskError.invalid("A goal attachment widened a project-bound reading tool.")
        }
        try setMode("attached")
        model.regenerateFinalReadingTask()
        try await awaitPlan()
        guard let revised = model.pendingFinalReadingTask(paperID: target.id), revised.revision == initial.revision + 1,
              revised.options.first?.evidenceAnchors?.first?.source.paperID == target.id,
              try String(contentsOf: seenURL, encoding: .utf8) == "attached" else {
            throw PaperDeskError.invalid("The shared excerpt did not reach goal generation or displaced its current-paper evidence.")
        }
        let reopened = try AppModel(store: LibraryStore(rootURL: model.store.rootURL),
                                    preferences: UserDefaults(suiteName: "paperdesk.selfcheck." + directory.lastPathComponent) ?? .standard)
        guard reopened.goalExcerptGrants(for: target).isEmpty,
              reopened.pendingFinalReadingTask(paperID: target.id)?.id == revised.id else {
            throw PaperDeskError.invalid("Reopening the reader lost the draft or retained the sharing grant.")
        }
        try setMode("wrong-evidence")
        model.regenerateFinalReadingTask()
        try await awaitPlan()
        guard try String(contentsOf: seenURL, encoding: .utf8) == "wrong-evidence",
              model.readingGoalPlanningError != nil,
              model.pendingFinalReadingTask(paperID: target.id)?.revision == revised.revision else {
            throw PaperDeskError.invalid("The planner accepted evidence from the wrong paper.")
        }

        try setMode("cancel")
        model.regenerateFinalReadingTask()
        let until = Date().addingTimeInterval(7)
        while !FileManager.default.fileExists(atPath: seenURL.path), model.readingGoalPlanning, Date() < until {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard model.readingGoalPlanning, FileManager.default.fileExists(atPath: seenURL.path) else {
            throw PaperDeskError.invalid("Cross-paper cancellation fixture did not start.")
        }
        model.removeGoalExcerpt(id: excerpt.id, from: target)
        try await awaitPlan()
        guard model.pendingFinalReadingTask(paperID: target.id)?.revision == revised.revision,
              model.goalExcerptGrants(for: target).isEmpty else {
            throw PaperDeskError.invalid("Revoking a running attachment wrote a new draft or left the attachment active.")
        }

        try model.attachGoalExcerpt(excerpt, to: target)
        model.openPaper(source)
        model.removeSelection(id: excerpt.id)
        model.openPaper(target)
        try setMode("invalid")
        model.regenerateFinalReadingTask()
        try await awaitPlan()
        guard !FileManager.default.fileExists(atPath: seenURL.path), model.readingGoalPlanningError != nil,
              model.pendingFinalReadingTask(paperID: target.id)?.revision == revised.revision else {
            throw PaperDeskError.invalid("A removed source selection could still be sent to the planner.")
        }
        model.removeGoalExcerpt(id: excerpt.id, from: target)
        let remaining = try model.attachedGoalExcerptCandidates(from: source, to: target)
        guard let nextExcerpt = remaining.first, let title = revised.options.first?.title else {
            throw PaperDeskError.invalid("Missing the remaining source excerpt or drafted goal.")
        }
        try model.attachGoalExcerpt(nextExcerpt, to: target)
        try model.confirmReadingGoalProposal(id: revised.id, revision: revised.revision, title: title)
        guard model.goalExcerptGrants(for: target).isEmpty else {
            throw PaperDeskError.invalid("Confirming the main goal retained the sharing grant.")
        }
        print("PASS: main-goal planning uses only explicitly attached cross-paper text, checks source validity, and cancels revoked access")
    }

    private static func checkReferenceImport() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/pd-ref-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let citingPDF = directory.appendingPathComponent("source.pdf")
        let citedPDF = directory.appendingPathComponent("cited.pdf")
        let citedTitle = "Spectral Measurement Examples"
        let quote = "We use the spectral measurement from [7] to bound the success probability."
        let unrelatedQuote = "The alternative construction uses Example [8]."
        let entry = "[7] Ada Example. \(citedTitle). 2024."
        try writeTextFixturePDF(["Example Source Paper", quote, unrelatedQuote, "References", entry], at: citingPDF)
        try writeTextFixturePDF([citedTitle, "Ada Example", "We construct a spectral measurement."], at: citedPDF)
        let store = try LibraryStore(rootURL: directory.appendingPathComponent("library"))
        let source = try store.importPDF(from: citingPDF, title: "Example Source Paper", pageCount: 1)
        try store.replacePDFBibliography(paperID: source.id, entries: [
            PaperReferenceDraft(label: "7", entryIndex: 0, authors: "Ada Example", firstAuthor: "Example",
                title: citedTitle, year: 2024, venue: nil, doi: nil, arxivID: "2401.01234", url: nil,
                rawText: entry, pageIndex: 0, pageLabel: "1", fingerprint: "reference-import-test")
        ], headingPageIndex: 0, parserVersion: PaperReferenceParser.version)
        let model = try AppModel(store: store)
        guard let reference = try store.references(paperID: source.id).first, model.selectedPaper?.id == source.id else {
            throw PaperDeskError.invalid("未能准备引用条目。")
        }
        let service = ReaderTools(model: model, boundPaperID: source.id, boundDocumentHash: source.fileHash)
        guard let snapshot = service.handle(BridgeRequest(method: "capture_reading_state")).result?["structuredContent"]["snapshot_id"] else {
            throw PaperDeskError.invalid("未能冻结来源文献。")
        }
        var arguments: [String: JSONValue] = [
            "reference_id": .string(reference.id), "snapshot_id": snapshot, "citation_page_index": .number(0),
            "citation_quote": .string(quote), "goal_title": .string("Reconstruct the spectral measurement"),
            "goal_reason": .string("The source uses this measurement to prove the probability bound."),
            "completion": .string("Explain which inputs and outcomes are needed for the bound.")
        ]
        var requests = 0
        func invoke(_ service: ReaderTools, fixture: URL) async -> JSONValue {
            let request = BridgeRequest(method: MCPProtocol.importReferencePaperTool, arguments: .object(arguments))
            return await service.handleReferenceImport(request) { url in
                requests += 1
                guard url.absoluteString == "https://arxiv.org/pdf/2401.01234" else {
                    throw PaperDeskError.invalid("未使用参考文献中已有的 PDF 地址。")
                }
                let copy = directory.appendingPathComponent("download-\(requests).pdf")
                try FileManager.default.copyItem(at: fixture, to: copy)
                return copy
            }.result ?? .null
        }
        arguments["citation_quote"] = .string(unrelatedQuote)
        let wrongCitation = await invoke(service, fixture: citedPDF)
        arguments["citation_quote"] = .string(entry)
        let bibliographyOnly = await invoke(service, fixture: citedPDF)
        arguments["citation_quote"] = .string(quote)
        model.scope = .selection
        let withheldQuote = await invoke(service, fixture: citedPDF)
        model.scope = .document
        guard [wrongCitation, bibliographyOnly, withheldQuote].allSatisfy({ $0["isError"].boolValue == true }),
              requests == 0 else {
            throw PaperDeskError.invalid("未共享的原文、另一条引用或书目本身触发了下载。")
        }
        let wrongPDF = await invoke(service, fixture: citingPDF)
        guard wrongPDF["isError"].boolValue == true, try model.store.papers().count == 1 else {
            throw PaperDeskError.invalid("与书目不匹配的 PDF 进入了资料库。")
        }

        let result = await invoke(service, fixture: citedPDF)
        let imported = result["structuredContent"]
        guard imported["status"] == .string("imported"), imported["goal_status"] == .string("pending"),
              let paperID = imported["paper_id"].stringValue, paperID != source.id,
              let path = imported["project_path"].stringValue,
              FileManager.default.fileExists(atPath: path + "/AGENTS.md"),
              let proposalID = imported["proposal_id"].stringValue,
              model.selectedPaper?.id == source.id,
              model.hasUnreadWrite(.goal, paperID: paperID),
              model.importedTarget(for: reference)?.id == paperID,
              let draft = model.pendingFinalReadingTask(paperID: paperID), draft.id == proposalID,
              draft.options.first?.completion == arguments["completion"]?.stringValue,
              draft.options.first?.reason == arguments["goal_reason"]?.stringValue,
              let origin = draft.referenceOrigin, origin.source.paperID == source.id,
              let citationContextID = origin.source.contextID,
              try model.store.context(id: citationContextID)?.sourceText == quote else {
            throw PaperDeskError.invalid("引用导入没有建立项目、保留原文出处或生成主目标草案。")
        }
        let reopened = try AppModel(store: LibraryStore(rootURL: model.store.rootURL))
        let reopenedService = ReaderTools(model: reopened, boundPaperID: source.id, boundDocumentHash: source.fileHash)
        let repeated = await invoke(reopenedService, fixture: citedPDF)
        guard repeated["structuredContent"]["status"] == .string("reused"),
              repeated["structuredContent"]["proposal_id"] == .string(proposalID), requests == 2,
              try reopened.store.papers().count == 2 else {
            throw PaperDeskError.invalid("重试或重启后重复下载了文献或重复生成了草案。")
        }
        reopened.openPaper(try reopened.store.paper(id: paperID))
        try reopened.confirmReadingGoalProposal(id: proposalID, revision: draft.revision, title: draft.options[0].title)
        let afterConfirmation = await invoke(reopenedService, fixture: citedPDF)
        guard afterConfirmation["structuredContent"]["goal_status"] == .string("accepted"),
              reopened.activeGoalSession?.referenceOrigin == origin, requests == 2 else {
            throw PaperDeskError.invalid("确认目标后丢失了原论文的引用出处。")
        }
        reopened.openGoalSource(origin.source)
        guard reopened.selectedPaper?.id == source.id, reopened.navigationRequest == origin.source.pageIndex else {
            throw PaperDeskError.invalid("无法从新目标跳回原论文的具体引用。")
        }
        print("PASS: referenced PDF import verifies its citation and identity, creates a bound project and reviewable goal, and safely reuses the result")
    }

    private static func checkRecursiveGoalPlanning() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/pdg-" + String(UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, paper) = try projectFixture(at: directory)
        try model.prepareQuestionProject()
        let motivation = " I saw the eigenstate evolution mentioned elsewhere.\nI want to understand its derivation. "
        guard model.readingGoalProgress.phase == .needsMotivation,
              model.createGoalSession(title: "An earlier personal goal"),
              let legacy = model.activeGoalSession,
              model.readingMotivation == nil,
              model.readingGoalProgress.phase == .needsGeneration,
              model.readingGoalProgress.motivation == legacy.title,
              model.readingGoalProgress.finalTask == nil,
              !model.hasConfirmedReadingTaskForSelectedPaper,
              model.saveReadingMotivation(motivation), !model.readingGoalPlanning,
              model.readingGoalProgress.phase == .needsGeneration,
              model.readingGoalProgress.goals.map(\.id) == [legacy.id],
              model.activeGoalSession?.id == legacy.id, try model.store.readingMotivation(paperID: paper.id) == motivation else {
            throw PaperDeskError.invalid("The motivation was not stored separately before confirmation.")
        }
        model.generateFinalReadingTask()

        func awaitDraft(revision: Int = 1, inline: Bool = true) async throws -> ReadingGoalProposal {
            let deadline = Date().addingTimeInterval(7)
            while Date() < deadline {
                let draft = inline ? model.pendingFinalReadingTask(paperID: paper.id)
                    : model.goalSessions.flatMap { model.pendingChildReadingProposals(goalID: $0.id) }.first
                if !model.readingGoalPlanning, let draft, draft.revision >= revision { return draft }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw PaperDeskError.invalid(model.readingGoalPlanningError ?? "The reading goal draft did not appear.")
        }

        let initialRoot = try await awaitDraft()
        guard initialRoot.motivation == motivation,
              let plannedEvidence = initialRoot.options.first?.evidenceAnchors?.first,
              let plannedContextID = plannedEvidence.source.contextID,
              let plannedContext = try model.store.context(id: plannedContextID),
              plannedContext.sourceText.contains("For a time-independent Hamiltonian"),
              !plannedContext.regions.isEmpty,
              model.readingGoalProgress.phase == .needsConfirmation,
              model.readingGoalProgress.draft?.id == initialRoot.id,
              model.readingGoalReviewRequest?.proposalID == initialRoot.id,
              try model.store.readingGoalProposalDrafts().isEmpty else {
            throw PaperDeskError.invalid("The final goal draft missed its motivation or matched PDF evidence.")
        }
        let bridge = ReaderTools(model: model, boundPaperID: paper.id, boundDocumentHash: paper.fileHash)
        func draftTool(_ method: String, _ parameters: [String: JSONValue] = [:]) throws -> JSONValue {
            let reply = bridge.handle(BridgeRequest(method: method, arguments: .object(parameters)))
            guard let result = reply.result, result["isError"].boolValue != true else {
                let detail = reply.result?["content"].arrayValue?.first?["text"].stringValue
                    ?? model.errorMessage ?? "No error details."
                throw PaperDeskError.invalid("Final task tool \(method) failed: \(detail)")
            }
            return result["structuredContent"]
        }
        func event(_ phase: String, id: String, client: String = "opencode", question: String, answer: String? = nil) throws -> JSONValue {
            let args: JSONValue = .object(["phase": .string(phase), "turn_id": .string(id),
                "client": .string(client), "conversation_id": .string("direct-reading-session"),
                "question": .string(question), "answer": answer.map(JSONValue.string) ?? .null])
            let response = bridge.handle(BridgeRequest(method: "reading_goal_turn", arguments: args))
            guard let result = response.result, result["isError"].boolValue != true else {
                throw PaperDeskError.invalid("External goal turn event failed: \(model.errorMessage ?? "unknown error")")
            }
            return result["structuredContent"]
        }

        model.readingGoalReviewRequest = nil
        model.readingGoalProposals.removeAll()
        try model.restoreFinalReadingTaskDrafts()
        guard model.pendingFinalReadingTask(paperID: paper.id)?.id == initialRoot.id,
              try model.store.readingGoalProposalDrafts().isEmpty else {
            throw PaperDeskError.invalid("Closing or restarting lost the pending final task.")
        }
        model.regenerateFinalReadingTask()
        guard model.pendingFinalReadingTask(paperID: paper.id)?.revision == initialRoot.revision else {
            throw PaperDeskError.invalid("Regeneration removed the currently reviewable draft.")
        }
        let root = try await awaitDraft(revision: initialRoot.revision + 1)
        guard root.id == initialRoot.id, root.motivation == initialRoot.motivation else {
            throw PaperDeskError.invalid("Regeneration created a second draft or changed the original motivation.")
        }
        let editRequest = "Update the wording of this final goal."
        _ = try event("start", id: "mcp-edit", client: "codex", question: editRequest)
        let draftStatus = try draftTool("reading_status")
        let visible = draftStatus["pending_final_task"]
        let finalTitle = root.options[0].title
        guard visible["proposal_id"].stringValue == root.id,
              visible["revision"].intValue == root.revision,
              visible["goal_number"].stringValue == "1",
              draftStatus["motivation"].stringValue == motivation,
              legacy.displayNumber(in: model.goalSessions) == "2" else {
            throw PaperDeskError.invalid("The pending main goal and motivation could not be discovered from external chat.")
        }
        let completionCriteria = "Derive the phase for a constant Hamiltonian."
        let goalExplanation = "Understand which assumption lets the evolution factor."
        _ = try draftTool("replace_reading_goal_proposal", [
            "proposal_id": .string(root.id), "revision": .number(Double(root.revision)),
            "options": .array([.object(["title": .string(finalTitle), "reason": .string(goalExplanation),
                                        "completion": .string(completionCriteria)])])
        ])
        let scopeBeforeEvidenceReview = model.scope
        model.scope = .document
        guard let wordingRevision = model.pendingFinalReadingTask(paperID: paper.id),
              wordingRevision.revision == root.revision + 1,
              wordingRevision.options.first?.evidenceAnchors == root.options.first?.evidenceAnchors,
              wordingRevision.options.first?.sourceLabel == root.options.first?.sourceLabel,
              let savedAnchor = wordingRevision.options.first?.evidenceAnchors?.first,
              let savedContextID = savedAnchor.source.contextID,
              let snapshotID = try draftTool("capture_reading_state")["snapshot_id"].stringValue,
              let secondContextID = try draftTool("cite_passage", ["snapshot_id": .string(snapshotID),
                  "page_index": .number(0), "quote": .string("Let H be a Hermitian operator")])["citation_id"].stringValue else {
            throw PaperDeskError.invalid("Editing goal wording lost its verified source, or a second source could not be marked.")
        }
        let keepAnchor: JSONValue = .object(["context_id": .string(savedContextID), "summary": .string(savedAnchor.summary)])
        let newAnchor: JSONValue = .object(["context_id": .string(secondContextID), "summary": .string("Identify the operator.")])
        let revisionArguments: [String: JSONValue] = [
            "proposal_id": .string(root.id), "revision": .number(Double(wordingRevision.revision)),
            "options": .array([.object(["title": .string(finalTitle), "evidence_anchors": .array([keepAnchor, newAnchor])])])
        ]
        let unverified = bridge.handle(BridgeRequest(method: "replace_reading_goal_proposal",
            arguments: .object(revisionArguments)))
        guard unverified.result?["isError"].boolValue == true,
              model.pendingFinalReadingTask(paperID: paper.id)?.revision == wordingRevision.revision else {
            throw PaperDeskError.invalid("The draft accepted a source outside its verified evidence snapshot.")
        }
        var verifiedArguments = revisionArguments
        verifiedArguments["snapshot_id"] = .string(snapshotID)
        let revised = try draftTool("replace_reading_goal_proposal", verifiedArguments)
        guard let visibleAnchors = revised["options"].arrayValue?.first?["evidence_anchors"].arrayValue,
              visibleAnchors.compactMap({ $0["context_id"].stringValue }) == [savedContextID, secondContextID] else {
            throw PaperDeskError.invalid("The revised proposal did not return both individually anchored sources.")
        }
        _ = try event("finish", id: "mcp-edit", client: "codex", question: editRequest, answer: "I revised the draft.")
        guard let savedDraft = model.pendingFinalReadingTask(paperID: paper.id),
              savedDraft.revision == wordingRevision.revision + 1,
              savedDraft.options.first?.evidenceAnchors?.count == 2,
              try model.store.readingGoalProposalDrafts().isEmpty,
              !model.readingGoalPlanning else {
            throw PaperDeskError.invalid("External editing lost the evidence or launched another planner.")
        }
        try model.confirmReadingGoalProposal(id: savedDraft.id, revision: savedDraft.revision,
            selections: [ReadingGoalProposalSelection(optionIndex: 0, title: finalTitle)],
            focusedOption: 0, scopeExplanation: nil)
        let confirmedStatus = try draftTool("reading_status")
        guard let lockedRoot = model.activeGoalSession, lockedRoot.motivation == motivation,
              model.pendingFinalReadingTask(paperID: paper.id) == nil, !model.readingGoalPlanning,
              lockedRoot.tasks.isEmpty,
              model.readingGoalProgress.phase == .inProgress,
              model.readingGoalProgress.currentTitle == finalTitle,
              model.readingGoalProgress.goals.map(\.id) == [lockedRoot.id, legacy.id],
              confirmedStatus["final_task_status"].stringValue == "saved",
              confirmedStatus["final_task"]["goal_id"].stringValue == lockedRoot.id,
              confirmedStatus["final_task"]["goal_number"].stringValue == "1",
              confirmedStatus["motivation"].stringValue == motivation,
              lockedRoot.scopeExplanation == goalExplanation,
              lockedRoot.evidenceAnchors == savedDraft.options.first?.evidenceAnchors,
              confirmedStatus["final_task"]["evidence_anchors"].arrayValue?.count == 2,
              lockedRoot.completionCriteria == completionCriteria,
              legacy.displayNumber(in: model.goalSessions) == "2",
              try model.store.readingFinalTaskDrafts().isEmpty else {
            throw PaperDeskError.invalid("Saving did not lock the task, or started decomposing before a reading turn.")
        }
        let pageBeforeEvidenceReview = model.currentPageIndex
        for anchor in lockedRoot.evidenceAnchors ?? [] {
            guard let contextID = anchor.source.contextID,
                  let context = try model.store.context(id: contextID) else {
                throw PaperDeskError.invalid("The confirmed goal lost its original passage geometry.")
            }
            model.openGoalSource(anchor.source)
            guard model.navigationRequest == context.pageIndex, model.navigationRegions == context.regions else {
                throw PaperDeskError.invalid("An evidence row did not navigate to its own original passage.")
            }
        }
        model.navigate(pageIndex: pageBeforeEvidenceReview)
        model.scope = .selection
        let restrictedStatus = try draftTool("reading_status")
        model.scope = scopeBeforeEvidenceReview
        let restrictedAnchors = restrictedStatus["final_task"]["evidence_anchors"].arrayValue ?? []
        guard restrictedAnchors.compactMap({ $0["context_id"].stringValue }) == [savedContextID] else {
            throw PaperDeskError.invalid("Selection-only scope did not limit evidence to the shared selection.")
        }
        var changedRoot = lockedRoot
        changedRoot.title = "Attempt to change the saved scope"
        do {
            try model.store.saveReadingGoal(changedRoot)
            throw PaperDeskError.invalid("A saved final task was editable.")
        } catch PaperDeskError.conflict { }
        model.generateFinalReadingTask()
        guard model.hasConfirmedReadingTaskForSelectedPaper else {
            throw PaperDeskError.invalid("The one-time task entry was enabled after confirmation.")
        }
        model.pauseGoalTracking()
        guard model.readingGoalProgress.phase == .paused, model.readingGoalProgress.goal?.id == lockedRoot.id,
              model.readingGoalProgress.currentTitle == nil,
              model.readingGoalProgress.goals.map(\.id) == [lockedRoot.id, legacy.id] else {
            throw PaperDeskError.invalid("Pausing hid the saved paper task or reported it as active.")
        }
        model.selectGoalSession(lockedRoot)

        let layer = try await awaitDraft(inline: false)
        guard layer.supportsMultiple, layer.options.count == 2,
              model.readingGoalReviewRequest?.proposalID == layer.id,
              model.pendingChildReadingProposals(goalID: lockedRoot.id).map(\.id) == [layer.id] else {
            throw PaperDeskError.invalid("A reading turn did not generate one selectable layer.")
        }
        try model.confirmReadingGoalProposal(id: layer.id, revision: layer.revision,
            selections: layer.options.enumerated().map { ReadingGoalProposalSelection(optionIndex: $0.offset, title: $0.element.title) },
            focusedOption: 0, scopeExplanation: nil)
        guard let parent = model.activeGoalLink, let parentTask = parent.taskID,
              let sibling = model.activeGoalSession?.tasks.first(where: { $0.id != parentTask }),
              model.readingGoalProgress.currentTask?.id == parentTask,
              model.readingGoalProgress.currentTitle == layer.options[0].title,
              try draftTool("reading_status")["current_goal"]["task_number"].stringValue == "1.1" else {
            throw PaperDeskError.invalid("The selected first-layer task did not become the focus.")
        }
        guard let projectCode = paper.projectCode, projectCode == "P001",
              model.goalReference(parent) == projectCode + "-1.1",
              try draftTool("reading_status")["current_goal"]["task_reference"].stringValue == projectCode + "-1.1",
              let activeRoot = model.activeGoalSession,
              try draftTool("get_goal_context", ["number": .string(projectCode + "-1.1")]) ==
                draftTool("get_goal_context", ["number": .string(activeRoot.stableCode(for: parentTask))]) else {
            throw PaperDeskError.invalid("Full and legacy goal references did not resolve to the same numbered task.")
        }
        guard model.setGoalTaskPrerequisites([sibling.id], for: parentTask, in: parent.goalID),
              !model.setGoalTaskPrerequisites([parentTask], for: sibling.id, in: parent.goalID),
              !model.setGoalTaskPrerequisites(["missing-goal"], for: parentTask, in: parent.goalID),
              try model.store.readingGoals().first(where: { $0.id == parent.goalID })?
                .tasks.first(where: { $0.id == parentTask })?.prerequisiteTaskIDs == [sibling.id],
              try draftTool("get_goal_context", ["number": .string("1.1")])["prerequisites"]
                .arrayValue?.first?["number"].stringValue == "1.2" else {
            throw PaperDeskError.invalid("Prerequisites did not persist, could not be read, or accepted a cycle.")
        }
        model.pauseGoalTracking()
        guard let paused = model.readingGoalProgress.goal, paused.currentTaskID == parentTask,
              model.readingGoalProgress.phase == .paused, model.readingGoalProgress.currentTask == nil else {
            throw PaperDeskError.invalid("Pausing did not keep the last task in the saved record.")
        }
        model.selectGoalSession(paused)
        guard model.readingGoalProgress.currentTask?.id == parentTask else {
            throw PaperDeskError.invalid("Resuming did not restore the current child task.")
        }

        let explain = "为什么可以这样算？"
        let explanation = "The assumption removes the time dependence from the Hamiltonian."
        let ordinary = "Please clarify the notation."
        let started = try event("start", id: "ordinary", question: ordinary)
        let finished = try event("finish", id: "ordinary", question: ordinary, answer: "It denotes time.")
        _ = try event("finish", id: "ordinary", question: ordinary, answer: "It denotes time.")
        let ordinaryAnswers = try model.store.chatSession(paperID: paper.id).messages.filter {
            $0.role == .assistant && $0.readingSnapshotID == started["snapshot_id"].stringValue
        }
        guard started["snapshot_id"] == finished["snapshot_id"], ordinaryAnswers.count == 1,
              ordinaryAnswers.first?.goalSuggestion == nil, !model.readingGoalPlanning,
              try model.store.readingGoalProposalDrafts().isEmpty else {
            throw PaperDeskError.invalid("An ordinary answer launched planning or was archived more than once.")
        }

        let snapshot = try draftTool("capture_reading_state", ["goal_assignment": .string("current")])
        model.selectGoalTask(nil)
        let localContext = try draftTool("get_goal_context", ["snapshot_id": snapshot["snapshot_id"]])
        let path = localContext["path"].arrayValue?.compactMap { $0["number"].stringValue }
        guard localContext == snapshot["goal_context"], path == ["1", "1.1"],
              localContext["path"].arrayValue?.first?["completion_criteria"].stringValue == completionCriteria,
              localContext["path"].arrayValue?.last?["completion_criteria"].stringValue == activeRoot.tasks.first(where: { $0.id == parentTask })?.completionCriteria else {
            throw PaperDeskError.invalid("The local goal context changed when the reader switched focus.")
        }
        let title = "Explain exactly when the assumption holds"
        let rationale = "The assumption controls which time evolutions can be factored."
        let recorded = try draftTool("save_discussion", [
            "snapshot_id": snapshot["snapshot_id"], "question": .string(explain), "answer": .string(explanation),
            "source_context_ids": .array([]), "idempotency_key": .string("local-goal-suggestion"),
            "goal_suggestion": .object(["title": .string(title), "evidence": .string(explain), "rationale": .string(rationale)])
        ])
        let discussion = try model.store.chatSession(paperID: paper.id)
        guard recorded["goal_suggestion_saved"].boolValue == true,
              let answer = discussion.messages.first(where: { $0.id == recorded["message_id"].stringValue }),
              answer.goalSuggestion?.rationale == rationale, try model.store.readingGoalProposalDrafts().isEmpty,
              model.activeGoalSession?.tasks.count == 2, !model.readingGoalPlanning,
              model.createGoalTask(title: title, from: answer),
              let child = model.activeGoalSession?.tasks.last,
              child.parentTaskID == parentTask, child.relationship == rationale,
              model.resolveGoalTask(child.id, understanding: explanation, from: answer),
              model.activeGoalLink?.taskID == parentTask else {
            throw PaperDeskError.invalid("An inline suggestion did not wait for the reader or keep the frozen parent and explanation.")
        }
        let outline = try draftTool("reading_status")["goal_outline"].arrayValue?.first?["sub_goals"].arrayValue ?? []
        guard outline.map({ $0["number"].stringValue }) == ["1.1", "1.2", "1.1.1"],
              outline.last?["parent_number"].stringValue == "1.1",
              outline.last?["completed"].boolValue == true else {
            throw PaperDeskError.invalid("The numbered goal outline did not preserve the hierarchy and completion.")
        }
        do {
            _ = try model.addReadingGoalTasks(
                [ReadingGoalTaskDraft(title: "Late suggestion", question: "A delayed question", source: child.source)],
                under: ReadingGoalLink(goalID: parent.goalID, taskID: child.id))
            throw PaperDeskError.invalid("An already completed parent accepted a delayed suggestion.")
        } catch PaperDeskError.conflict { }

        guard let goalID = model.activeGoalSession?.id,
              model.completeGoalSession(understanding: "I can explain why the time evolution factors."),
              model.readingGoalProgress.phase == .completed, model.readingGoalProgress.goal?.id == goalID,
              let record = model.goalSessions.first(where: { $0.id == goalID })?.finalRecord,
              record.contains(motivation), record.contains(finalTitle),
              record.contains(projectCode + "-1.1.1 " + title), record.contains(explanation) else {
            throw PaperDeskError.invalid("The final record did not retain the motivation, path, and explanation.")
        }
        guard model.createGoalSession(title: "An additional paper task"), model.activeGoalSession?.id != goalID,
              let additional = model.activeGoalLink,
              model.goalSessions.first(where: { $0.id == goalID })?.title == finalTitle,
              model.activeGoalSession?.displayNumber(in: model.goalSessions) == "3" else {
            throw PaperDeskError.invalid("An additional task overwrote the earlier final task.")
        }
        let crossRootDraft = ReadingGoalTaskDraft(title: "Reuse the evolution result",
            question: "Which earlier result applies?", source: lockedRoot.source)
        model.pauseGoalTracking()
        let crossRootTask = try model.addReadingGoalTasks([crossRootDraft], under: additional).first?.taskID
        guard let crossRootTask, model.activeGoalLink == nil,
              model.setGoalTaskPrerequisites([parentTask], for: crossRootTask, in: additional.goalID),
              try draftTool("get_goal_context", ["number": .string(projectCode + "-3.1")])["prerequisites"]
                .arrayValue?.first?["reference"].stringValue == projectCode + "-1.1",
              var reversed = model.goalSessions.first(where: { $0.id == goalID }),
              let parentIndex = reversed.tasks.firstIndex(where: { $0.id == parentTask }) else {
            throw PaperDeskError.invalid("A new task resumed a paused goal or lost its cross-root prerequisite.")
        }
        reversed.tasks[parentIndex].prerequisiteTaskIDs.append(crossRootTask)
        do {
            try model.store.saveReadingGoal(reversed)
            throw PaperDeskError.invalid("A cross-root prerequisite cycle was accepted.")
        } catch PaperDeskError.conflict { }
        print("PASS: grounded root and first layer, restart recovery, MCP revision, locked root, checked goal prerequisites, non-blocking local refinement, and reader-confirmed completion")
        print("PASS: paper goal progress distinguishes saved motivation, pending draft, active root or child, paused records, and completed records")
    }

    private static func checkProjectConfiguration(_ project: URL, paper: Paper, library: URL, connector: URL) throws {
        let instructionsURL = project.appendingPathComponent("AGENTS.md")
        let reviewerURL = project.appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("agents", isDirectory: true)
            .appendingPathComponent("paperdesk-answer-reviewer.toml")
        let feedbackURL = reviewerURL.deletingLastPathComponent().appendingPathComponent("paperdesk-feedback-analyst.toml")
        let codexReference = project.appendingPathComponent(".codex/agents/paperdesk-reference-renderer.toml")
        let openCodeReference = project.appendingPathComponent(".opencode/agents/paperdesk-reference-renderer.md")
        let currentMarker = "<!-- paperdesk:begin v28 -->"
        let adviserTOML = project.appendingPathComponent(".codex/agents/paperdesk-reading-adviser.toml")
        let adviserMD = project.appendingPathComponent(".opencode/agents/paperdesk-reading-adviser.md")

        // A new project gets both the managed instructions and the dedicated
        // reviewer role. Keep these checks independent of any real Codex CLI.
        let freshInstructions = try String(contentsOf: instructionsURL, encoding: .utf8)
        let freshReviewer = try String(contentsOf: reviewerURL, encoding: .utf8)
        let freshFeedback = try String(contentsOf: feedbackURL, encoding: .utf8)
        guard freshInstructions.contains(currentMarker), freshInstructions.contains("<!-- paperdesk:end -->"),
              freshInstructions.contains(CodexPaperProject.localGoalInstruction),
              freshInstructions.contains(CodexPaperProject.projectGoalReferenceInstruction),
              freshInstructions.contains(CodexPaperProject.mainGoalReviewInstruction),
              freshInstructions.contains(CodexPaperProject.inlineChildGoalInstruction),
              freshInstructions.contains(CodexPaperReview.instructions),
              freshInstructions.contains(CodexPaperFeedback.instructions),
              freshInstructions.contains(PaperReadingAdviser.instructions),
              try String(contentsOf: adviserTOML, encoding: .utf8).contains(#"name = "paperdesk-reading-adviser""#),
              try String(contentsOf: adviserTOML, encoding: .utf8).contains("suggest="),
              try String(contentsOf: adviserMD, encoding: .utf8).contains("suggest="),
              try String(contentsOf: adviserMD, encoding: .utf8).contains("mode: subagent"),
              freshInstructions.contains(PaperReferenceRenderer.receiptProjectInstruction),
              freshInstructions.contains(CodexPaperProject.receiptDiscussionInstruction),
              freshInstructions.contains(CodexPaperProject.referenceImportInstruction),
              freshInstructions.contains(CodexPaperProject.verifiedCitationInstruction),
              freshInstructions.contains(CodexPaperProject.currentFocusInstruction),
              !freshInstructions.contains(CodexPaperProject.currentCitationInstruction),
              try String(contentsOf: codexReference, encoding: .utf8).contains("developer_instructions"),
              try String(contentsOf: openCodeReference, encoding: .utf8).contains("mode: subagent"),
              freshReviewer.contains(#"name = "paperdesk-answer-reviewer""#),
              freshFeedback.contains(#"name = "paperdesk-feedback-analyst""#),
              freshFeedback.contains("developer_instructions") else {
            throw PaperDeskError.invalid("新项目没有生成阅读规则、复核角色或反馈分析角色。")
        }

        // A released v27 project has the previous goal-assignment behavior.
        // It must be recognized as generated content and upgraded to v28,
        // which adds the current-focus rule for external questions.
        let fromV27 = "<!-- paperdesk:begin v27 -->\n"
            + CodexPaperProject.v27Instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            + "\n<!-- paperdesk:end -->\n"
        try fromV27.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("旧项目未升级当前目标跟随规则。")
        }

        let fromV26 = fromV27.replacingOccurrences(of: "<!-- paperdesk:begin v27 -->", with: "<!-- paperdesk:begin v26 -->")
            .replacingOccurrences(of: CodexPaperProject.verifiedCitationInstruction,
                                  with: CodexPaperProject.legacyVerifiedCitationInstruction)
            .replacingOccurrences(of: CodexPaperReview.instructions, with: CodexPaperReview.previousInstructions)
        try CodexPaperReview.previousRole.write(to: reviewerURL, atomically: true, encoding: .utf8)
        for (file, data) in try PaperReferenceRenderer.previousFiles() {
            try data.write(to: project.appendingPathComponent(file))
        }
        try fromV26.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions,
              try String(contentsOf: reviewerURL, encoding: .utf8) == freshReviewer,
              try String(contentsOf: codexReference, encoding: .utf8).contains("narrowly targeted"),
              try String(contentsOf: openCodeReference, encoding: .utf8).contains("narrowly targeted") else {
            throw PaperDeskError.invalid("旧阅读项目未更新为按需标注规则。")
        }
        // A released v26 body already had evidence_anchors but called the
        // destination a sidebar. It is generated content and should migrate
        // to the current floating-panel wording as well.
        let legacySidebarV26 = fromV26.replacingOccurrences(
            of: CodexPaperProject.mainGoalReviewInstruction,
            with: CodexPaperProject.legacySidebarMainGoalReviewInstruction)
        try legacySidebarV26.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("带 evidence_anchors 的旧版侧栏规则没有迁移到目标浮窗。")
        }

        let legacyCurrentInstructions = fromV26.replacingOccurrences(
            of: CodexPaperProject.mainGoalReviewInstruction,
            with: CodexPaperProject.legacyMainGoalReviewInstruction)
        try legacyCurrentInstructions.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("旧版目标说明没有迁移到目标浮窗。")
        }

        let fromV25 = fromV26.replacingOccurrences(of: "<!-- paperdesk:begin v26 -->", with: "<!-- paperdesk:begin v25 -->")
            .replacingOccurrences(of: "\n" + PaperReadingAdviser.instructions, with: "")
            .replacingOccurrences(of: CodexPaperProject.mainGoalReviewInstruction,
                                  with: CodexPaperProject.legacyMainGoalReviewInstruction)
        try fromV25.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("旧项目未升级阅读顾问规则。")
        }
        let fromV24 = fromV25.replacingOccurrences(of: "<!-- paperdesk:begin v25 -->", with: "<!-- paperdesk:begin v24 -->")
            .replacingOccurrences(of: CodexPaperProject.legacyVerifiedCitationInstruction, with: CodexPaperProject.currentCitationInstruction)
        try fromV24.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("旧项目未升级公式核对与批量标注规则。")
        }
        let fromV23 = fromV24.replacingOccurrences(of: "<!-- paperdesk:begin v24 -->", with: "<!-- paperdesk:begin v23 -->")
            .replacingOccurrences(of: "\n" + CodexPaperProject.referenceImportInstruction, with: "")
        try fromV23.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("旧论文项目没有加载引用文献导入规则。")
        }

        let fromV22 = fromV23.replacingOccurrences(of: "<!-- paperdesk:begin v23 -->", with: "<!-- paperdesk:begin v22 -->")
            .replacingOccurrences(of: CodexPaperProject.receiptDiscussionInstruction, with: CodexPaperProject.saveDiscussionInstruction)
            .replacingOccurrences(of: PaperReferenceRenderer.receiptProjectInstruction, with: PaperReferenceRenderer.projectInstruction)
        try (fromV22 + "\n# Reader preferences\n").write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions + "\n# Reader preferences\n" else {
            throw PaperDeskError.invalid("旧项目未改用回执规则，或读者的自定义说明丢失。")
        }

        let fromV21 = fromV22.replacingOccurrences(of: "<!-- paperdesk:begin v22 -->", with: "<!-- paperdesk:begin v21 -->")
            .replacingOccurrences(of: CodexPaperProject.localGoalInstruction, with: CodexPaperProject.legacyLocalGoalInstructionV21)
            .replacingOccurrences(of: CodexPaperProject.inlineChildGoalInstruction, with: CodexPaperProject.legacyInlineChildGoalInstructionV21)
            .replacingOccurrences(of: CodexPaperProject.inlineGoalParentInstruction, with: CodexPaperProject.legacyInlineGoalParentInstructionV21)
        try fromV21.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("旧项目仍在使用上一版的目标创建规则。")
        }

        let fromPreviousVersion = fromV21.replacingOccurrences(of: "<!-- paperdesk:begin v21 -->", with: "<!-- paperdesk:begin v20 -->")
            .replacingOccurrences(of: CodexPaperProject.legacyInlineChildGoalInstructionV21, with: CodexPaperProject.goalSuggestionDraftInstruction)
            .replacingOccurrences(of: CodexPaperProject.legacyInlineGoalParentInstructionV21, with: CodexPaperProject.goalSuggestionParentInstruction)
        try fromPreviousVersion.write(to: instructionsURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions else {
            throw PaperDeskError.invalid("旧项目仍在引导旧式子目标确认流程。")
        }

        for version in 4...18 {
            var previous = fromV21.replacingOccurrences(of: "<!-- paperdesk:begin v21 -->", with: "<!-- paperdesk:begin v\(version) -->")
                .replacingOccurrences(of: CodexPaperProject.mainGoalReviewInstruction, with: CodexPaperProject.reviseOverallGoalInstruction)
                .replacingOccurrences(of: CodexPaperProject.legacyMainGoalReviewInstruction,
                                      with: CodexPaperProject.reviseOverallGoalInstruction)
                .replacingOccurrences(of: CodexPaperProject.legacyInlineChildGoalInstructionV21, with: CodexPaperProject.goalSuggestionDraftInstruction)
                .replacingOccurrences(of: CodexPaperProject.legacyInlineGoalParentInstructionV21, with: CodexPaperProject.goalSuggestionParentInstruction)
            if version < 18 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.projectGoalReferenceInstruction,
                                                          with: CodexPaperProject.numberedGoalsInstruction)
            }
            if version < 17 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.legacyLocalGoalInstructionV21, with: CodexPaperProject.goalSuggestionTrackingInstruction)
            }
            if version < 16 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.numberedGoalsInstruction, with: CodexPaperProject.goalVisibilityInstruction)
                    .replacingOccurrences(of: CodexPaperProject.reviseOverallGoalInstruction, with: CodexPaperProject.goalProposalInstruction)
            }
            if version < 15 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.goalSuggestionParentInstruction + "\n", with: "")
                    .replacingOccurrences(of: CodexPaperProject.goalSuggestionTrackingInstruction, with: CodexPaperProject.goalTrackingInstruction)
                    .replacingOccurrences(of: CodexPaperProject.goalSuggestionDraftInstruction, with: CodexPaperProject.goalProposalRevisionInstruction)
            }
            if version < 14 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.goalVisibilityInstruction + "\n", with: "")
                    .replacingOccurrences(of: CodexPaperProject.aiReadingInstruction, with: CodexPaperProject.goalInstruction)
            }
            if version < 13 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.goalProposalRevisionInstruction + "\n", with: "")
            }
            if version < 12 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.goalProposalInstruction + "\n", with: "")
            }
            if version < 11 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.goalTrackingInstruction + "\n", with: "")
            }
            if version < 10 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.referenceInstruction + "\n", with: "")
            }
            if version == 10 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.currentCitationInstruction,
                                                         with: CodexPaperProject.legacyScopedCitationInstruction)
                    .replacingOccurrences(of: CodexPaperReview.previousInstructions, with: CodexPaperProject.legacyReviewInstruction)
            }
            if version < 9 {
                previous = previous.replacingOccurrences(of: PaperReferenceRenderer.projectInstruction + "\n", with: "")
            }
            if version < 8 {
                previous = previous.replacingOccurrences(of: CodexPaperProject.currentCitationInstruction, with: CodexPaperProject.citationInstruction)
            }
            if version < 7 {
                previous = previous.replacingOccurrences(of: CodexPaperFeedback.instructions + "\n", with: "")
            }
            if version < 6 {
                previous = previous.replacingOccurrences(of: CodexPaperReview.previousInstructions + "\n", with: "")
            }
            try previous.write(to: instructionsURL, atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: feedbackURL)
            _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
            guard try String(contentsOf: instructionsURL, encoding: .utf8) == freshInstructions,
                  try String(contentsOf: feedbackURL, encoding: .utf8) == freshFeedback else {
                throw PaperDeskError.invalid("旧版阅读项目刷新后缺少反馈分析配置。")
            }
        }

        let stableInstructions = try Data(contentsOf: instructionsURL)
        let stableReviewer = try Data(contentsOf: reviewerURL)
        let codexConfig = project.appendingPathComponent(".codex/config.toml")
        let currentConfig = try String(contentsOf: codexConfig, encoding: .utf8)
        let referenceApproval = "[mcp_servers.paperdesk.tools.verify_reference]\napproval_mode = \"approve\"\n\n"
        func approvalSuffix(_ tools: [String]) -> String {
            "\n" + tools.map { "[mcp_servers.paperdesk.tools.\($0)]\napproval_mode = \"approve\"" }
                .joined(separator: "\n\n") + "\n"
        }
        let goalApproval = approvalSuffix(MCPProtocol.readingGoalDraftWriteTools)
        let importApproval = approvalSuffix([MCPProtocol.importReferencePaperTool])
        guard currentConfig.contains(referenceApproval), currentConfig.contains(goalApproval),
              currentConfig.contains(importApproval) else {
            throw PaperDeskError.invalid("Codex 项目缺少参考文献导入、核实或目标提议工具授权。")
        }
        let previousConfig = currentConfig.replacingOccurrences(of: importApproval, with: "")
        try previousConfig.write(to: codexConfig, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: codexConfig, encoding: .utf8) == currentConfig else {
            throw PaperDeskError.invalid("旧项目未获得参考文献导入工具。")
        }
        let revisionsApproval = approvalSuffix(Array(MCPProtocol.readingGoalDraftWriteTools.dropFirst()))
        try previousConfig.replacingOccurrences(of: revisionsApproval, with: "").write(to: codexConfig, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: codexConfig, encoding: .utf8) == currentConfig else {
            throw PaperDeskError.invalid("已有目标提议项目未获得草稿改版工具。")
        }
        let priorConfig = previousConfig.replacingOccurrences(of: goalApproval, with: "")
        let oldConnectorConfig = priorConfig.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.hasPrefix("command = ") ? #"command = "/an/old/PaperDesk.app/Contents/Helpers/paperdesk-mcp""# : String(line)
        }.joined(separator: "\n")
        try oldConnectorConfig.write(to: codexConfig, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: codexConfig, encoding: .utf8) == currentConfig else {
            throw PaperDeskError.invalid("旧项目未获得目标提议工具。")
        }
        try priorConfig.replacingOccurrences(of: referenceApproval, with: "").write(to: codexConfig, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try Data(contentsOf: instructionsURL) == stableInstructions,
              try Data(contentsOf: reviewerURL) == stableReviewer,
              try String(contentsOf: feedbackURL, encoding: .utf8) == freshFeedback,
              try String(contentsOf: codexConfig, encoding: .utf8) == currentConfig else {
            throw PaperDeskError.invalid("重复刷新项目配置时改变了稳定的生成内容。")
        }

        let customizedReviewer = """
        # User-owned reviewer role
        name = "paperdesk-answer-reviewer"
        description = "Use my project-specific review preferences."
        developer_instructions = "Keep this custom reviewer configuration."
        """
        try "custom adviser".write(to: adviserTOML, atomically: true, encoding: .utf8)
        try "custom adviser".write(to: adviserMD, atomically: true, encoding: .utf8)
        try customizedReviewer.write(to: reviewerURL, atomically: true, encoding: .utf8)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        guard try String(contentsOf: adviserTOML, encoding: .utf8) == "custom adviser",
              try String(contentsOf: adviserMD, encoding: .utf8) == "custom adviser",
              try String(contentsOf: reviewerURL, encoding: .utf8) == customizedReviewer else {
            throw PaperDeskError.invalid("刷新项目配置时覆盖了同名的自定义 reviewer 文件。")
        }

        let originalInstructions = "# Custom project guidance\n\nKeep this text when refreshing PaperDesk.\n"
        try originalInstructions.write(to: instructionsURL, atomically: true, encoding: .utf8)
        let configURL = project.appendingPathComponent("opencode.json")
        let existingConfig = Data(#"{"theme":"custom","mcp":{"other":{"enabled":false},"paperdesk":{"type":"local","command":["/old/paperdesk-mcp"],"enabled":false,"timeout":8000}}}"#.utf8)
        try existingConfig.write(to: configURL)

        for _ in 0..<2 {
            _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        }
        let updated = try String(contentsOf: instructionsURL, encoding: .utf8)
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        let servers = config?["mcp"] as? [String: [String: Any]]
        guard updated == originalInstructions,
              config?["theme"] as? String == "custom", servers?["other"]?["enabled"] as? Bool == false,
              servers?["paperdesk"]?["enabled"] as? Bool == false,
              servers?["paperdesk"]?["timeout"] as? Int == 8000,
              (servers?["paperdesk"]?["command"] as? [String])?.first == connector.path,
              try String(contentsOf: reviewerURL, encoding: .utf8) == customizedReviewer else {
            throw PaperDeskError.invalid("刷新接入配置后，项目自定义内容未保留或出现了重复配置。")
        }

        let unrecognized = Data("{ // Existing config with comments\n  \"theme\": \"custom\"\n}\n".utf8)
        try unrecognized.write(to: configURL)
        try? OpenCodeQuestionAdapter().writeProjectConfiguration(
            project: project, connector: connector, arguments: CodexPaperProject.arguments(paper: paper, library: library))
        guard try Data(contentsOf: configURL) == unrecognized else {
            throw PaperDeskError.invalid("刷新接入配置时覆盖了无法识别的 OpenCode 设置。")
        }
        try existingConfig.write(to: configURL)
        _ = try CodexPaperProject.create(paper: paper, library: library, connector: connector)
        print("PASS: project refresh preserves custom instructions and OpenCode settings")
    }

    private static func checkUnnamedClient(model: AppModel, paper: Paper, service: ReaderTools) throws {
        let launch = try model.mcpLaunchConfiguration(bound: true, clientLabel: "Codex")
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: launch.command)
        helper.arguments = launch.arguments
        let stdin = Pipe()
        helper.standardInput = stdin
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        defer {
            try? stdin.fileHandleForWriting.close()
            helper.waitUntilExit()
        }

        let pid = helper.processIdentifier
        let deadline = Date().addingTimeInterval(5)
        repeat {
            model.refreshDetectedMCPProcessesNow()
            if model.detectedMCPProcesses.contains(where: { $0.pid == pid }) { break }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        guard model.detectedMCPProcesses.contains(where: { $0.pid == pid }),
              model.connectedClients(forPaperID: paper.id).isEmpty else {
            throw PaperDeskError.invalid("未握手的连接进程显示为了已连接客户端。")
        }

        let identity = "selfcheck-unnamed"
        _ = service.handle(BridgeRequest(method: "__mcp_client_heartbeat", arguments: .object([
            "_bound_paper_id": .string(paper.id), "_bound_document_hash": .string(paper.fileHash),
            "_conversation_id": .string(identity), "_client_pid": .number(Double(pid))
        ])))
        let connections = model.connectedClients(forPaperID: paper.id)
        guard connections.count == 1, connections.first?.id == identity,
              connections.first?.displayName == "Codex", connections.first?.clientID == "codex" else {
            throw PaperDeskError.invalid("已确认的无名连接没有从对应进程识别出 Codex。")
        }
        _ = service.handle(BridgeRequest(method: "__mcp_client_disconnected", arguments: .object([
            "_conversation_id": .string(identity)
        ])))
        guard model.connectedClients(forPaperID: paper.id).isEmpty else {
            throw PaperDeskError.invalid("断开后，仍在运行的辅助进程被显示为已连接。")
        }
        print("PASS: idle helpers stay hidden and the matching process names an anonymous live connection")
    }

    static func checkReadingState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferenceDomain = "paperdesk.selfcheck." + directory.lastPathComponent
        guard let preferences = UserDefaults(suiteName: preferenceDomain) else {
            throw PaperDeskError.invalid("无法打开自检设置。")
        }
        defer { preferences.removePersistentDomain(forName: preferenceDomain) }
        let (model, paper) = try projectFixture(at: directory)
        let store = model.store
        let saved = try store.readingState(paperID: paper.id)
        let service = ReaderTools(model: model)
        guard model.codexProjectURL == nil, model.codexLastContact[paper.id] == nil else {
            throw PaperDeskError.invalid("未配置的项目显示了已有连接。")
        }
        let connector = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let project = try CodexPaperProject.create(paper: paper, library: store.rootURL, connector: connector)
        try checkProjectConfiguration(project, paper: paper, library: store.rootURL, connector: connector)
        model.refreshCodexProjectStatus()
        guard model.codexProjectURL?.resolvingSymlinksInPath().path == project.resolvingSymlinksInPath().path,
              model.codexProjectBindingValid, model.codexLastContact[paper.id] == nil else {
            throw PaperDeskError.invalid("项目准备状态与访问状态混淆。")
        }
        _ = service.handle(BridgeRequest(method: "reading_status"))
        _ = service.handle(BridgeRequest(method: "reading_status", arguments: .object([
            "_bound_paper_id": .string(paper.id), "_bound_document_hash": .string("wrong-pdf-hash")
        ])))
        guard model.codexLastContact[paper.id] == nil else {
            throw PaperDeskError.invalid("全局调用或错误绑定被计为项目访问。")
        }
        _ = service.handle(BridgeRequest(method: "__mcp_client_heartbeat", arguments: .object([
            "_bound_paper_id": .string(paper.id), "_bound_document_hash": .string(paper.fileHash),
            "_conversation_id": .string("selfcheck-live"), "_client_name": .string("opencode"),
            "_client_version": .string("selfcheck"), "_client_pid": .number(12345)
        ])))
        guard model.connectedClients(forPaperID: paper.id).contains(where: {
            $0.clientName == "opencode" && $0.clientID == "opencode" && $0.processID == 12345
        }) else {
            throw PaperDeskError.invalid("MCP 心跳没有登记实时连接。")
        }
        _ = service.handle(BridgeRequest(method: "__mcp_client_disconnected", arguments: .object([
            "_conversation_id": .string("selfcheck-live")
        ])))
        guard !model.connectedClients(forPaperID: paper.id).contains(where: { $0.clientName == "opencode" }) else {
            throw PaperDeskError.invalid("MCP 断开后仍显示连接。")
        }
        try checkUnnamedClient(model: model, paper: paper, service: service)
        func boundTool(_ name: String, _ args: [String: JSONValue] = [:], expectError: Bool = false) throws -> JSONValue {
            var params = args
            params["_bound_paper_id"] = .string(paper.id)
            params["_bound_document_hash"] = .string(paper.fileHash)
            let response = service.handle(BridgeRequest(method: name, arguments: .object(params)))
            guard let result = response.result, (result["isError"].boolValue ?? false) == expectError else {
                throw PaperDeskError.invalid("项目操作检查失败 \(name) \((try? response.result?.encodedText()) ?? "")")
            }
            return result
        }
        let capture = try boundTool("capture_reading_state")
        guard model.codexLastContact[paper.id] != nil,
              let snapshotID = capture["structuredContent"]["snapshot_id"].stringValue,
              let snapshot = try store.readingSnapshot(id: snapshotID),
              capture["content"].arrayValue?.filter({ $0["type"].stringValue == "image" }).count == 2,
              capture["content"].arrayValue?.first?["text"].stringValue?.contains("time-independent") == true else {
            throw PaperDeskError.invalid("项目没有同时收到两张原公式图与条件文字。")
        }
        for client in ["Codex", "OpenCode", "Future harness"] {
            let status = try boundTool(MCPProtocol.connectionStatusTool, ["_client_name": .string(client)])["structuredContent"]
            guard status == capture["structuredContent"]["connection_policy"],
                  status["connected"].boolValue == true,
                  status["citation_mode"].stringValue == "selected_passages" else {
                throw PaperDeskError.invalid("不同客户端没有收到一致的连接与标注权限。")
            }
        }
        model.allowsAICitationMarks = false
        guard try boundTool(MCPProtocol.connectionStatusTool)["structuredContent"]["citation_mode"].stringValue == "disabled",
              try boundTool("cite_passage", [
                  "snapshot_id": .string(snapshotID), "selection_context_id": .string(saved.selections[0].id)
              ], expectError: true)["structuredContent"]["code"].stringValue == "citation_marks_disabled",
              try store.snapshotCitations(snapshotID: snapshotID).isEmpty,
              try !AppModel(store: store, preferences: preferences).allowsAICitationMarks else {
            throw PaperDeskError.invalid("关闭标注后权限未生效或未保存。")
        }
        model.allowsAICitationMarks = true
        let contactTime = model.codexLastContact[paper.id]
        let reopenedContactModel = try AppModel(store: LibraryStore(rootURL: store.rootURL))
        reopenedContactModel.openPaper(paper)
        guard reopenedContactModel.scope == .document else {
            throw PaperDeskError.invalid("重启后没有恢复全文读取。")
        }
        guard let contactTime, let restoredContact = reopenedContactModel.codexLastContact[paper.id],
              abs(restoredContact.timeIntervalSince(contactTime)) < 1 else {
            throw PaperDeskError.invalid("项目访问记录没有在重新打开后恢复。")
        }
        let ids = saved.selections.map(\.id)
        let firstSelection = saved.selections[0]
        model.showSelection(firstSelection.context)
        let focused = try boundTool("capture_reading_state")["structuredContent"]
        let previous = try boundTool("get_reading_snapshot", ["snapshot_id": .string(snapshotID)])["structuredContent"]
        let live = try boundTool("reading_status")["structuredContent"]
        reopenedContactModel.openPaper(paper)
        guard focused["context_id"].stringValue == firstSelection.id,
              focused["active_in_reader"].boolValue == true,
              focused["selections"].arrayValue?.compactMap({ $0["context_id"].stringValue }) == ids,
              live["context_id"].stringValue == firstSelection.id,
              reopenedContactModel.context?.id == firstSelection.id,
              previous["context_id"].stringValue == ids.last else {
            throw PaperDeskError.invalid("点回已有选区后，实时状态、快照或恢复的指向有误。")
        }
        model.recordDisplayedPage(saved.pageIndex, visibleRegions: saved.visibleRegions)
        model.removeSelection(id: ids[1])
        guard let page = model.document?.page(at: 2) else { throw PaperDeskError.missing("缺少新选区测试页。") }
        let thirdBounds = CGRect(x: 40, y: 640, width: 460, height: 30)
        model.captureRegion(pageIndex: 2, bounds: thirdBounds, imageData: try PDFRegionRenderer.render(page: page, bounds: thirdBounds))
        let secondSource = directory.appendingPathComponent("Another version.pdf")
        guard let other = PDFDocument(url: store.pdfURL(for: paper)), let first = other.page(at: 0) else {
            throw PaperDeskError.missing("无法准备第二篇测试文献。")
        }
        first.addAnnotation(PDFAnnotation(bounds: CGRect(x: 40, y: 80, width: 16, height: 16), forType: .text, withProperties: nil))
        guard other.write(to: secondSource) else { throw PaperDeskError.invalid("无法生成第二篇测试文献。") }
        // Keep the first paper's explicit restriction while opening another
        // paper. A bound request for the background paper must use that
        // paper's scope, rather than the currently visible paper's scope.
        model.scope = .selection
        model.openPDF(url: secondSource)
        guard let otherPaper = model.selectedPaper, otherPaper.id != paper.id, model.activeSelections.isEmpty else {
            throw PaperDeskError.conflict("第二篇文献继承了第一篇文献的选区。")
        }
        guard model.codexProjectURL == nil, model.codexLastContact[otherPaper.id] == nil else {
            throw PaperDeskError.invalid("切换论文后项目状态串到了另一篇。")
        }
        let status = try boundTool("reading_status")["structuredContent"]
        let background = try boundTool("capture_reading_state")["structuredContent"]
        guard status["paper"]["paper_id"].stringValue == paper.id, status["active_in_reader"].boolValue == false,
              background["paper"]["paper_id"].stringValue == paper.id,
              background["active_in_reader"].boolValue == false,
              background["updated_at"].stringValue == status["updated_at"].stringValue else {
            throw PaperDeskError.conflict("项目跟随了阅读器当前打开的另一篇文献。")
        }
        _ = try boundTool("read_pages", ["paper_id": .string(otherPaper.id), "page_indices": .array([.number(0)])], expectError: true)
        _ = try boundTool("read_pages", ["paper_id": .string(paper.id), "page_indices": .array([.number(0)])], expectError: true)
        _ = try boundTool("search_discussions", ["paper_id": .string(otherPaper.id)], expectError: true)
        let wrongPaper = service.handle(BridgeRequest(method: "search_notes",
                                                       arguments: .object(["paper_id": .string(paper.id)])))
        guard wrongPaper.result?["isError"].boolValue == true else {
            throw PaperDeskError.invalid("通用连接读到了阅读器未打开的论文笔记。")
        }
        let restored = try AppModel(store: LibraryStore(rootURL: store.rootURL))
        restored.openPaper(paper)
        guard restored.activeSelections.map(\.label) == ["A", "C", "D"],
              restored.currentPageIndex == 1,
              restored.restoredViewport == saved.visibleRegions.first,
              try restored.store.readingSnapshot(id: snapshot.id)?.state.selections.map(\.id) == ids else {
            throw PaperDeskError.invalid("移除或恢复选区改变了已固定的提问状态。")
        }
        let archive: [String: JSONValue] = ["snapshot_id": .string(snapshot.id), "question": .string("How is B related to A?"),
                                            "answer": .string("Both use H."), "source_context_ids": .array(ids.map(JSONValue.string)),
                                            "idempotency_key": .string("test-discussion")]
        let entry = try boundTool("save_discussion", archive)["structuredContent"]["message_id"].stringValue
        let again = try boundTool("save_discussion", archive)["structuredContent"]["message_id"].stringValue
        let stored = try restored.store.chatSession(paperID: paper.id)
        model.openPaper(paper)
        let anchoredIDs = model.activeSelections.map(\.id)
        let noteArguments: [String: JSONValue] = [
            "context_ids": .array(anchoredIDs.map(JSONValue.string)),
            "content": .string("Compare the two equations."), "idempotency_key": .string("test-anchored-note")
        ]
        let anchored = try boundTool("submit_note_draft", noteArguments)
        restored.showSelection(saved.selections[1].context)
        guard let entry, entry == again, stored.messages.count == 2, stored.messages.last?.sourceContextIDs == ids,
              let noteID = anchored["structuredContent"]["note_id"].stringValue,
              try restored.store.noteContextIDs(noteID: noteID) == anchoredIDs,
              restored.navigationRequest == 1, restored.navigationRegions == saved.selections[1].context.regions else {
            throw PaperDeskError.invalid("讨论、重复写入或多出处回跳验证失败。")
        }
        let pageNote: [String: JSONValue] = ["content": .string("Freeze the initial page."),
                                             "idempotency_key": .string("test-page-note")]
        let initialPageNote = try boundTool("submit_note_draft", pageNote)["structuredContent"]
        model.recordDisplayedPage(0, visibleRegions: [])
        let retriedPageNote = try boundTool("submit_note_draft", pageNote)["structuredContent"]
        guard let pageNoteID = initialPageNote["note_id"].stringValue,
              retriedPageNote["note_id"].stringValue == pageNoteID,
              retriedPageNote["note"]["page_index"].intValue == saved.pageIndex else {
            throw PaperDeskError.invalid("翻页后重试笔记没有保留原页和同一条记录。")
        }
        model.recordDisplayedPage(saved.pageIndex, visibleRegions: saved.visibleRegions)
        let candidates = try boundTool("extractive_candidates", [
            "paper_id": .string(paper.id), "page_indices": .array([.number(0), .number(1), .number(2)])
        ])["structuredContent"]["candidates"].arrayValue ?? []
        guard let choice = candidates.first(where: { $0["text"].stringValue?.contains("Hermitian operator") == true }),
              let choiceID = choice["id"].stringValue else { throw PaperDeskError.missing("未取得原文候选。") }
        let additional = Array(candidates.filter { $0["page_index"].intValue == 1 }.prefix(2))
        let additionalIDs = additional.compactMap { $0["id"].stringValue }
        guard additionalIDs.count == 2 else { throw PaperDeskError.missing("缺少可供重排的原文候选。") }
        var summary: [String: JSONValue] = [
            "paper_id": .string(paper.id), "document_hash": .string(paper.fileHash),
            "candidate_ids": .array([.string("P1S9999")]), "idempotency_key": .string("test-summary")
        ]
        _ = try boundTool("save_extractive_summary", summary, expectError: true)
        summary["candidate_ids"] = .array(([choiceID] + additionalIDs).map(JSONValue.string))
        let summaryResult = try boundTool("save_extractive_summary", summary)["structuredContent"]
        guard let summaryID = summaryResult["note_id"].stringValue,
              summaryResult["status"].stringValue == "draft",
              try store.extractiveSummary(noteID: summaryID).map(\.id) == [choiceID] + additionalIDs,
              try store.extractiveCoverage(noteID: summaryID)?.textPageIndices == [0, 1, 2] else {
            throw PaperDeskError.invalid("Codex 的原文摘录没有保留逐字出处或页码覆盖。")
        }
        var conflictingSummary = summary
        conflictingSummary["candidate_ids"] = .array([.string(choiceID)])
        _ = try boundTool("save_extractive_summary", conflictingSummary, expectError: true)
        guard let draft = model.notes.first(where: { $0.id == summaryID }),
              model.saveExcerptAsNote(draft, content: "这是一条改写笔记。"),
              let rewritten = model.notes.first(where: { $0.content == "这是一条改写笔记。" }),
              rewritten.kind == "note", rewritten.status == "accepted",
              try store.extractiveSummary(noteID: rewritten.id).isEmpty,
              model.reviewExtractiveDraft(draft, sourceIDs: [additionalIDs[1], choiceID], confirm: true),
              model.notes.contains(where: { $0.id == summaryID && $0.status == "accepted" && $0.pageIndex == 1 }),
              try store.extractiveSummary(noteID: summaryID).map(\.text) ==
                [additional[1]["text"].stringValue ?? "", choice["text"].stringValue ?? ""] else {
            throw PaperDeskError.invalid("原文摘录无法审核，或改写内容被误当成原句。")
        }
        let reviewedSummary = try boundTool("save_extractive_summary", summary)["structuredContent"]
        guard reviewedSummary["note_id"].stringValue == summaryID, reviewedSummary["status"].stringValue == "accepted",
              reviewedSummary["source_count"].intValue == 2 else {
            throw PaperDeskError.invalid("重试旧摘录改变了用户已确认的记录。")
        }
        guard model.saveManualDiscussion(question: "手动提问", answer: "保留完整回答",
                                         attachSelections: true, sharedWithAI: false),
              let manualID = model.discussion.last?.id,
              model.discussion.last?.manuallyRecorded == true,
              model.discussion.last?.sharedWithAI == false,
              model.discussion.last?.sourceContextIDs == anchoredIDs else {
            throw PaperDeskError.invalid("手动问答或原文出处未保存。")
        }
        model.setManualDiscussionSharing(discussionID: manualID, shared: true)
        guard model.discussion.suffix(2).allSatisfy({ $0.sharedWithAI == true }) else {
            throw PaperDeskError.invalid("手动问答的分享没有同时设置到问题和回答。")
        }
        let manualDetail = try boundTool("get_discussion", ["discussion_id": .string(manualID)])["structuredContent"]
        guard manualDetail["question"].stringValue == "手动提问",
              manualDetail["answer"].stringValue == "保留完整回答" else {
            throw PaperDeskError.invalid("MCP 没有读到已分享的完整手动问答。")
        }
        model.setManualDiscussionSharing(discussionID: manualID, shared: false)
        _ = try boundTool("get_discussion", ["discussion_id": .string(manualID)], expectError: true)
        guard try LibraryStore(rootURL: store.rootURL).chatSession(paperID: paper.id)
            .messages.suffix(2).allSatisfy({ $0.sharedWithAI == false }) else {
            throw PaperDeskError.invalid("重开后没有保留手动问答的分享决定。")
        }
        let matches = try boundTool("search_discussions", ["query": .string("Both use H")])["structuredContent"]["discussions"]
        guard matches.arrayValue?.first?["discussion_id"].stringValue == entry else {
            throw PaperDeskError.invalid("历史问答未按关键词检索。")
        }
        let draftRequest: [String: JSONValue] = [
            "content": .string("两式都用到 H"), "linked_discussion_id": .string(entry),
            "idempotency_key": .string("discussion-note")
        ]
        let draftResult = try boundTool("submit_note_draft", draftRequest)["structuredContent"]
        guard let draftID = draftResult["note_id"].stringValue,
              draftResult["status"].stringValue == "draft",
              try boundTool("submit_note_draft", draftRequest)["structuredContent"]["note_id"].stringValue == draftID,
              let discussionNote = model.notes.first(where: { $0.id == draftID }),
              discussionNote.discussionID == entry,
              try store.noteContextIDs(noteID: draftID) == ids else {
            throw PaperDeskError.invalid("讨论提炼草稿缺少关联信息，或重复请求创建了新记录。")
        }
        _ = try boundTool("get_note", ["note_id": .string(draftID)], expectError: true)
        let unapproved = try boundTool("search_notes", ["query": .string("两式都用到")])["structuredContent"]["notes"]
        guard unapproved.arrayValue?.isEmpty == true,
              model.updateNote(discussionNote, content: "确认后修订的笔记", status: "accepted"),
              !model.pdfAnnotationNoteIDs.contains(draftID) else {
            throw PaperDeskError.invalid("讨论提炼草稿没有遵守笔记审核流程。")
        }
        let approved = try boundTool("get_note", ["note_id": .string(draftID)])["structuredContent"]
        guard approved["content"].stringValue == "确认后修订的笔记",
              approved["discussion_id"].stringValue == entry else {
            throw PaperDeskError.invalid("确认后的笔记无法通过 MCP 检索。")
        }
        let longText = String(repeating: "α🙂\n", count: 10_000)
        let longArchive = try boundTool("save_discussion", [
            "snapshot_id": .string(snapshot.id), "question": .string("保留全文"),
            "answer": .string(longText), "idempotency_key": .string("test-long-discussion"),
            "source_context_ids": .array([])
        ])["structuredContent"]
        guard let longID = longArchive["message_id"].stringValue else { throw PaperDeskError.missing("长讨论未保存。") }
        let firstPart = try boundTool("get_discussion", ["discussion_id": .string(longID)])["structuredContent"]
        guard let nextOffset = firstPart["answer_next_offset"].intValue else {
            throw PaperDeskError.invalid("长讨论没有提供续读位置。")
        }
        let secondPart = try boundTool("get_discussion", [
            "discussion_id": .string(longID), "answer_offset": .number(Double(nextOffset))
        ])["structuredContent"]
        guard let head = firstPart["answer"].stringValue, let tail = secondPart["answer"].stringValue,
              head + tail == longText, secondPart["answer_next_offset"] == .null else {
            throw PaperDeskError.invalid("长讨论分段读取时损失了内容。")
        }
        try checkReadingFeedback(snapshotID: snapshot.id) { name, arguments, expectError in
            try boundTool(name, arguments, expectError: expectError)["structuredContent"]
        }
        print("PASS: cross-page A/B/C, stable labels, frozen sources, paper switch, restart, review navigation and idempotent discussion")
        print("PASS: project extractive save accepts verified source IDs, rejects unknown ones and records coverage")
        print("PASS: editable excerpt review, rephrased notes, and offline discussion with durable sharing")
        print("PASS: historical search, per-paper access, manual sharing and approved note retrieval")
    }

    private static func checkReadingFeedback(
        snapshotID: String, tool: (String, [String: JSONValue], Bool) throws -> JSONValue
    ) throws {
        let archive: [String: JSONValue] = [
            "_client_name": .string("Codex"), "_conversation_id": .string("feedback-check"),
            "snapshot_id": .string(snapshotID), "question": .string("What does H do?"),
            "answer": .string("It generates the evolution."), "source_context_ids": .array([]),
            "idempotency_key": .string("feedback-check-first"), "answer_mode": .string("direct")
        ]
        func messageID(_ parameters: [String: JSONValue]) throws -> String {
            guard let id = try tool("save_discussion", parameters, false)["message_id"].stringValue else {
                throw PaperDeskError.missing("反馈测试的问答没有归档。")
            }
            return id
        }
        let first = try messageID(archive)
        var followUp = archive
        followUp["idempotency_key"] = .string("feedback-check-follow-up")
        followUp["question"] = .string("还是没看懂。H 怎么决定下一步？")
        followUp["answer"] = .string("Here is the missing step.")
        followUp["answer_mode"] = .string("self_review")
        followUp["feedback"] = .object(["kind": .string("unclear"), "evidence": .string("还是没看懂")])
        _ = try tool("save_discussion", followUp, true)
        followUp["previous_discussion_id"] = .string(first)
        var forged = followUp
        forged["feedback"] = .object(["kind": .string("unclear"), "evidence": .string("用户原话里没有的内容")])
        _ = try tool("save_discussion", forged, true)
        let second = try messageID(followUp)
        guard try messageID(followUp) == second else { throw PaperDeskError.conflict("反馈重试生成了重复记录。") }

        let secondDiscussion = try tool("get_discussion", ["discussion_id": .string(second)], false)
        let messages = secondDiscussion["messages"].arrayValue ?? []
        guard messages.first?["feedback"]["answer_id"].stringValue == first,
              messages.first?["feedback"]["evidence"].stringValue == "还是没看懂",
              messages.last?["answer_mode"].stringValue == "self_review" else {
            throw PaperDeskError.conflict("阅读反馈没有保留用户原话或关联正确的上一条回答。")
        }

        followUp["idempotency_key"] = .string("feedback-check-neutral")
        followUp["question"] = .string("这一步在另一种情况下怎么用？")
        followUp["feedback"] = .object(["kind": .string("follow_up"), "evidence": .string("这一步在另一种情况下怎么用？")])
        _ = try tool("save_discussion", followUp, true)
        followUp["previous_discussion_id"] = .string(second)
        _ = try messageID(followUp)
        let modes = try tool("reading_feedback_summary", [:], false)["by_answer_mode"].arrayValue ?? []
        let direct = modes.first { $0["answer_mode"].stringValue == "direct" }
        let selfReview = modes.first { $0["answer_mode"].stringValue == "self_review" }
        guard direct?["unclear"].intValue == 1, direct?["follow_up"].intValue == 0,
              selfReview?["follow_up"].intValue == 1, selfReview?["unclear"].intValue == 0 else {
            throw PaperDeskError.conflict("反馈统计没有按被回应的答案模式正确计数。")
        }
        print("PASS: grounded feedback links to the previous answer, retries safely, and keeps ordinary follow-ups separate")
    }

    static func checkGoalSidebar() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-goal-sidebar-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, paper) = try projectFixture(at: directory)
        try model.createGoalSession(title: "Explain the time evolution", for: paper)
        guard let goal = model.activeGoalSession, let context = model.activeSelections.last?.context else {
            throw PaperDeskError.invalid("缺少目标界面自检所需的目标和文献选区。")
        }

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1170, height: 780),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: ReaderView(model: model))
        window.contentView = hosting
        window.orderBack(nil)

        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            hosting.layoutSubtreeIfNeeded()
        }
        settle()
        let source = ReadingGoalSource(paperID: paper.id, documentHash: paper.fileHash,
                                       pageIndex: context.pageIndex, contextID: context.id)
        let parent = ReadingGoalLink(goalID: goal.id)
        let proposal = ReadingGoalProposal(id: "self-check-inline-child", paperTitle: paper.title, clientName: nil,
            options: [
                ReadingGoalProposalOption(title: "Trace the assumption", reason: "It determines the form of the evolution.",
                                          source: source,
                                          evidenceAnchors: [ReadingGoalEvidence(summary: "The assumption fixes the time evolution.",
                                                                                source: source)]),
                ReadingGoalProposalOption(title: "Compare the two operators", reason: "The expansion makes the distinction clear.",
                                          source: source)
            ], source: source, scope: .firstLayer(parent: parent, parentTitle: goal.title))
        let knownWindows = Set(NSApp.windows.map(\.windowNumber))
        _ = try model.submitReadingGoalProposal(proposal)
        settle()
        guard model.readingGoalReviewRequest == nil,
              model.pendingChildReadingProposals(goalID: goal.id).map(\.id) == [proposal.id],
              model.activeGoalSession?.currentTaskID == nil,
              Set(NSApp.windows.map(\.windowNumber)) == knownWindows else {
            throw PaperDeskError.invalid("阅读器未在目标浮窗接收待确认子目标，或打开了额外窗口。")
        }

        try model.confirmReadingGoalProposal(id: proposal.id, revision: proposal.revision, title: proposal.options[0].title)
        settle()
        let saved = model.activeGoalSession?.tasks.first { $0.id == model.activeGoalSession?.currentTaskID }
        guard model.pendingChildReadingProposals(goalID: goal.id).isEmpty,
              saved?.title == proposal.options[0].title,
              saved?.evidenceAnchors == proposal.options[0].evidenceAnchors,
              Set(NSApp.windows.map(\.windowNumber)) == knownWindows else {
            throw PaperDeskError.invalid("子目标确认后没有切换到正式任务，或没有保留已核对的出处。")
        }
        print("PASS: pending sub-goals and the active goal appear inline in the reader without an extra window")
    }

    static func checkRegionPreview() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-region-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.pdf")
        try SamplePDF.create(at: source)
        let model = try AppModel(store: LibraryStore(rootURL: directory.appendingPathComponent("library")))
        model.openPDF(url: source)
        guard let document = model.document, let page = document.page(at: 0) else {
            throw PaperDeskError.invalid("框选检查无法打开示例 PDF。")
        }

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 650),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = PDFReaderContainer(frame: window.contentView?.bounds ?? .zero)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let reader = host.pdfView
        reader.document = document
        reader.autoScales = true
        reader.layoutDocumentView()
        reader.layoutSubtreeIfNeeded()
        let visiblePage = reader.convert(page.bounds(for: .cropBox), from: page).intersection(reader.bounds)
        guard visiblePage.width > 170, visiblePage.height > 130 else {
            throw PaperDeskError.invalid("框选检查没有可见的 PDF 页面。")
        }
        let start = reader.convert(NSPoint(x: visiblePage.midX - 65, y: visiblePage.midY - 40), to: nil)
        let end = reader.convert(NSPoint(x: visiblePage.midX + 65, y: visiblePage.midY + 40), to: nil)
        let midpoint = NSPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let overlay = host.overlay
        guard host.subviews.last === overlay, host.hitTest(start) !== overlay else {
            throw PaperDeskError.invalid("预览层未正确覆盖 PDF 或拦截了普通鼠标操作。")
        }
        host.onRegionCaptured = { pageIndex, bounds, data in
            model.captureRegion(pageIndex: pageIndex, bounds: bounds, imageData: data)
        }
        host.formulaCaptureEnabled = true
        guard host.hitTest(start) === overlay else {
            throw PaperDeskError.invalid("框选开启后，未接收到鼠标拖动。")
        }
        let samplePoint = overlay.convert(midpoint, from: nil)
        let before = try paintSample(of: overlay, at: samplePoint)
        try overlay.mouseDown(with: dragEvent(.leftMouseDown, at: start, in: window))
        try overlay.mouseDragged(with: dragEvent(.leftMouseDragged, at: end, in: window))
        let during = try paintSample(of: overlay, at: samplePoint)
        guard during.alphaComponent > before.alphaComponent + 0.03,
              during.blueComponent > during.redComponent + 0.1 else {
            throw PaperDeskError.invalid("拖动时没有绘制蓝色预览。")
        }
        try overlay.mouseUp(with: dragEvent(.leftMouseUp, at: end, in: window))
        guard overlay.dragBounds == nil, let selection = model.activeSelections.first,
              selection.label == "A", selection.context.imageRelativePath != nil,
              selection.context.pageIndex == 0, let region = selection.context.regions.first else {
            throw PaperDeskError.invalid("松开鼠标后没有捕获公式区域。")
        }

        host.formulaCaptureEnabled = false
        guard host.hitTest(start) !== overlay else {
            throw PaperDeskError.invalid("关闭框选后未恢复 PDF 的鼠标操作。")
        }
        overlay.markedSelections = [selection]
        let box = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
        let screen = overlay.convert(reader.convert(box, from: page), from: reader)
        let badgePoint = NSPoint(x: screen.minX + 3, y: screen.maxY + 12)
        let savedShade = try paintSample(of: overlay, at: samplePoint)
        let badge = try paintSample(of: overlay, at: badgePoint)
        guard savedShade.alphaComponent > before.alphaComponent + 0.03,
              badge.alphaComponent > 0.9, badge.redComponent > badge.greenComponent else {
            throw PaperDeskError.invalid("已保存的框选没有显示阴影和字母标记。")
        }
        var overlappingContext = selection.context
        overlappingContext.id = UUID().uuidString
        overlay.markedSelections.append(ReadingSelection(label: "B", context: overlappingContext))
        let secondBadge = try paintSample(of: overlay, at: NSPoint(x: badgePoint.x + 20, y: badgePoint.y))
        guard secondBadge.alphaComponent > 0.9 else {
            throw PaperDeskError.invalid("重叠框选遮住了第二个字母标记。")
        }
        model.clearSelections()
        overlay.markedSelections = model.activeSelections
        let clearedBadge = try paintSample(of: overlay, at: badgePoint)
        guard clearedBadge.alphaComponent < 0.05 else {
            throw PaperDeskError.invalid("清空选区后仍显示旧的字母标记。")
        }
        print("PASS: real AppKit drag paints the preview before mouse-up, saves the region, and restores normal hit testing")
        print("PASS: saved region shade and letter remain visible until the selection is cleared")
    }

    static func checkQuestionBubble() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-bubble-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, _) = try projectFixture(at: directory)
        model.cancelProjectNamePrompt()
        let application = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 1100, height: 690)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: ReaderView(model: model))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)

        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            hosting.layoutSubtreeIfNeeded()
        }
        func findEditor(in view: NSView) -> NSTextView? {
            guard !view.isHidden else { return nil }
            if let editor = view as? NSTextView, editor.isEditable, !editor.isFieldEditor { return editor }
            return view.subviews.lazy.compactMap { findEditor(in: $0) }.first
        }
        func findReader(in view: NSView) -> PDFReaderContainer? {
            if let reader = view as? PDFReaderContainer { return reader }
            return view.subviews.lazy.compactMap { findReader(in: $0) }.first
        }
        func pointer(at start: NSPoint, to end: NSPoint? = nil) throws {
            let events: [(NSEvent.EventType, NSPoint)] = end.map { destination in
                let middle = NSPoint(x: (start.x + destination.x) / 2, y: (start.y + destination.y) / 2)
                return [(.leftMouseDown, start), (.leftMouseDragged, middle), (.leftMouseDragged, destination), (.leftMouseUp, destination)]
            } ?? [(.leftMouseDown, start), (.leftMouseUp, start)]
            let startTime = ProcessInfo.processInfo.systemUptime
            for (index, step) in events.enumerated() {
                guard let event = NSEvent.mouseEvent(with: step.0, location: step.1, modifierFlags: [],
                    timestamp: startTime + Double(index) * 0.02, windowNumber: window.windowNumber,
                    context: nil, eventNumber: index, clickCount: 1, pressure: step.0 == .leftMouseUp ? 0 : 1) else {
                    throw PaperDeskError.invalid("无法创建提问气泡检查事件。")
                }
                application.postEvent(event, atStart: false)
            }
            let deadline = Date().addingTimeInterval(0.1)
            while let event = application.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                application.sendEvent(event)
            }
            settle()
        }

        settle()
        guard let reader = findReader(in: hosting) else {
            throw PaperDeskError.invalid("无法定位准备检查提问气泡的 PDF 阅读区。")
        }
        guard findEditor(in: hosting) == nil else { throw PaperDeskError.invalid("检查前已出现多行输入框。") }
        let readerFrame = reader.convert(reader.bounds, to: nil)
        let original = NSPoint(x: readerFrame.maxX - 33, y: readerFrame.minY + 33)
        let moved = NSPoint(x: original.x - 125, y: original.y + 95)
        try pointer(at: original)
        guard let editor = findEditor(in: hosting), let editorScroll = editor.enclosingScrollView,
              let composerScroll = editorScroll.enclosingScrollView else {
            throw PaperDeskError.invalid("点击提问气泡后没有显示可滚动的输入框。")
        }
        let inputHeight = editorScroll.contentSize.height
        let composerHeight = composerScroll.bounds.height
        guard inputHeight >= 185, composerHeight < readerFrame.height - 90 else {
            throw PaperDeskError.invalid("提问框高度不合适（输入区 \(inputHeight)，面板 \(composerHeight)）。")
        }
        try pointer(at: original)
        guard findEditor(in: hosting) == nil else { throw PaperDeskError.invalid("再次点击提问气泡后没有关闭输入框。") }
        try pointer(at: original, to: moved)
        guard findEditor(in: hosting) == nil else { throw PaperDeskError.invalid("拖动提问气泡时误打开了输入框。") }
        try pointer(at: moved)
        guard findEditor(in: hosting) != nil else { throw PaperDeskError.invalid("拖动后点击提问气泡没有打开输入框。") }
        print("PASS: the composer hugs its content (\(composerHeight) points) with a \(inputHeight)-point editor")
        print("PASS: the question bubble opens and closes the editor by click, and can be dragged without opening it")
    }

    static func checkReaderSelectionMarks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-reader-marks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.pdf")
        try SamplePDF.create(at: source)
        guard let preferences = UserDefaults(suiteName: "paperdesk.selfcheck." + directory.lastPathComponent) else {
            throw PaperDeskError.invalid("无法打开自检设置。")
        }
        let model = try AppModel(store: LibraryStore(rootURL: directory.appendingPathComponent("library")), preferences: preferences)
        model.openPDF(url: source)
        guard let document = model.document, let page = document.page(at: 0), let secondPage = document.page(at: 1) else {
            throw PaperDeskError.invalid("无法打开选区标记自检文献。")
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 690),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: ReaderView(model: model))
        window.contentView = hosting
        func settle(_ duration: TimeInterval = 0.15) {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(duration))
            hosting.layoutSubtreeIfNeeded()
        }
        func findReader(in view: NSView) -> PDFReaderContainer? {
            if let reader = view as? PDFReaderContainer { return reader }
            for child in view.subviews {
                if let reader = findReader(in: child) { return reader }
            }
            return nil
        }
        window.orderBack(nil)
        settle()
        guard let host = findReader(in: hosting) else { throw PaperDeskError.invalid("未找到实际阅读窗口的 PDF 视图。") }
        let pdfView = host.pdfView
        let overlay = host.overlay
        let readerWidth = host.bounds.width
        func assertMark(_ selection: ReadingSelection, on page: PDFPage) throws {
            guard let region = selection.context.regions.first else { throw PaperDeskError.invalid("阅读窗口未保存选区坐标。") }
            let box = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
            let rect = overlay.convert(pdfView.convert(box, from: page), from: pdfView)
            let shade = try paintSample(of: overlay, at: NSPoint(x: rect.midX, y: rect.midY))
            let badge = try paintSample(of: overlay, at: NSPoint(x: rect.minX + 3, y: rect.maxY + 12))
            guard shade.alphaComponent > 0.05, badge.alphaComponent > 0.9 else {
                throw PaperDeskError.invalid("实际阅读窗口未显示 \(selection.label) 的阴影和字母（阴影 \(shade.alphaComponent)，字母 \(badge.alphaComponent)）。")
            }
            guard selection.isAI ? badge.blueComponent > badge.redComponent : badge.redComponent > badge.blueComponent else {
                throw PaperDeskError.invalid("阅读窗口的 \(selection.label) 标记颜色与来源不符。")
            }
        }

        model.formulaCaptureMode = true
        settle()
        let visiblePage = pdfView.convert(page.bounds(for: .cropBox), from: page).intersection(pdfView.bounds)
        let start = pdfView.convert(NSPoint(x: visiblePage.midX - 95, y: visiblePage.midY - 30), to: nil)
        let end = pdfView.convert(NSPoint(x: visiblePage.midX + 95, y: visiblePage.midY + 30), to: nil)
        guard host.hitTest(host.convert(start, from: nil)) === overlay else {
            throw PaperDeskError.invalid("阅读窗口的框选工具没有收到鼠标拖动。")
        }
        try overlay.mouseDown(with: dragEvent(.leftMouseDown, at: start, in: window))
        try overlay.mouseDragged(with: dragEvent(.leftMouseDragged, at: end, in: window))
        try overlay.mouseUp(with: dragEvent(.leftMouseUp, at: end, in: window))
        settle(2)
        guard let first = model.activeSelections.first, first.label == "A", first.context.imageRelativePath != nil else {
            throw PaperDeskError.invalid("实际窗口拖动后没有保存框选 A。")
        }
        try assertMark(first, on: page)
        guard let undoManager = window.undoManager, undoManager.canUndo else {
            throw PaperDeskError.invalid("阅读窗口没有登记公式框选的撤销操作。")
        }
        undoManager.undo()
        settle()
        guard model.activeSelections.isEmpty, overlay.markedSelections.isEmpty, undoManager.canRedo else {
            throw PaperDeskError.invalid("撤销公式框选后仍显示原标记。")
        }
        undoManager.redo()
        settle()
        try assertMark(first, on: page)
        pdfView.go(to: secondPage)
        settle()
        pdfView.go(to: page)
        settle()
        try assertMark(first, on: page)
        print("PASS: region marks survive mouse-up, the preview timeout, and page changes in ReaderView")

        model.formulaCaptureMode = false
        settle()
        guard let passage = document.findString("Saved notes should return", withOptions: []).first,
              let passagePage = passage.pages.first else {
            throw PaperDeskError.invalid("未找到阅读窗口的文字选区示例。")
        }
        pdfView.go(to: passage)
        settle()
        pdfView.setCurrentSelection(passage, animate: false)
        settle()
        pdfView.clearSelection()
        settle(2)
        guard let text = model.activeSelections.last, text.label == "B", text.context.imageRelativePath == nil else {
            throw PaperDeskError.invalid("实际窗口划选后没有保存文字选区 B。")
        }
        try assertMark(text, on: passagePage)

        guard let paper = model.selectedPaper else { throw PaperDeskError.invalid("未找到焦点自检文献。") }
        let connector = ReaderTools(model: model)
        func tool(_ name: String, _ arguments: [String: JSONValue] = [:]) throws -> JSONValue {
            var arguments = arguments
            arguments["_client_name"] = .string("Codex")
            arguments["_client_version"] = .string("test")
            guard let reply = connector.handle(BridgeRequest(method: name, arguments: .object(arguments))).result else {
                throw PaperDeskError.invalid("未收到引用自检工具返回。")
            }
            return reply
        }
        let quote = "Let H be a Hermitian operator"
        let secondQuote = "Saved notes should return"
        guard let secondPageIndex = document.findString(secondQuote, withOptions: [.literal]).first?.pages.first.map({ document.index(for: $0) }) else {
            throw PaperDeskError.invalid("未找到第二处引用示例。")
        }
        let captured = try tool("capture_reading_state")["structuredContent"]
        guard let snapshotID = captured["snapshot_id"].stringValue,
              captured["context_id"].stringValue == text.id else {
            throw PaperDeskError.invalid("未能冻结包含人工选区的阅读状态。")
        }

        let pageBeforeUndo = model.currentPageIndex
        guard undoManager.canUndo else {
            throw PaperDeskError.invalid("阅读窗口没有登记文字焦点的撤销操作。")
        }
        undoManager.undo()
        settle()
        guard model.activeSelections == [first], overlay.markedSelections == [first],
              model.currentPageIndex == pageBeforeUndo,
              try model.store.readingState(paperID: paper.id).selections == [first],
              try model.store.readingSnapshot(id: snapshotID)?.state.selections == [first, text],
              undoManager.canRedo else {
            throw PaperDeskError.invalid("撤销文字焦点没有只移除最新标记，或改变了页码与已归档的阅读快照。")
        }
        undoManager.redo()
        settle()
        guard model.activeSelections == [first, text], overlay.markedSelections == [first, text],
              try model.store.readingState(paperID: paper.id).selections == [first, text] else {
            throw PaperDeskError.invalid("重做文字焦点没有恢复原来的标记。")
        }
        try assertMark(text, on: passagePage)
        print("PASS: native undo and redo update the focus marks without changing previously frozen selections")

        // The old AI focus channel is closed: the tool no longer exists.
        guard try tool("mark_reading_focus", ["document_hash": .string(paper.fileHash),
                                              "page_index": .number(0),
                                              "quote": .string(quote)])["isError"].boolValue == true else {
            throw PaperDeskError.invalid("AI 焦点通道没有被关闭。")
        }

        let file = model.store.readingPDFURL(for: paper)
        let original = try Data(contentsOf: file)
        let navigationBefore = model.navigationSerial
        model.scope = .document
        let firstCitation = try tool("cite_passage", ["snapshot_id": .string(snapshotID),
                                                      "document_hash": .string(paper.fileHash),
                                                      "page_index": .number(0),
                                                      "quote": .string(quote)])["structuredContent"]
        guard firstCitation["number"].intValue == 1,
              firstCitation["citation_id"].stringValue?.isEmpty == false,
              model.activeSelections.count == 2,
              model.context?.id == text.id,
              model.navigationSerial == navigationBefore,
              try Data(contentsOf: file) == original else {
            throw PaperDeskError.invalid("引用改变了人工选区、导航或 PDF 内容。")
        }
        let repeatedCitation = try tool("cite_passage", ["snapshot_id": .string(snapshotID),
                                                         "document_hash": .string(paper.fileHash),
                                                         "page_index": .number(0),
                                                         "quote": .string(quote)])["structuredContent"]
        guard repeatedCitation["citation_id"].stringValue == firstCitation["citation_id"].stringValue,
              repeatedCitation["number"].intValue == 1,
              try model.store.snapshotCitations(snapshotID: snapshotID).count == 1 else {
            throw PaperDeskError.invalid("重复引用没有复用原有编号。")
        }
        let secondCitation = try tool("cite_passage", ["snapshot_id": .string(snapshotID),
                                                       "document_hash": .string(paper.fileHash),
                                                       "page_index": .number(Double(secondPageIndex)),
                                                       "quote": .string(secondQuote)])["structuredContent"]
        guard secondCitation["number"].intValue == 2,
              try model.store.snapshotCitations(snapshotID: snapshotID).count == 2 else {
            throw PaperDeskError.invalid("第二条引用没有递增编号。")
        }

        // Previously shared passages can be cited without granting page access.
        model.scope = .selection
        let selectedSnapshot = try tool("capture_reading_state")["structuredContent"]
        guard let selectedSnapshotID = selectedSnapshot["snapshot_id"].stringValue,
              selectedSnapshot["connection_policy"]["citation_mode"].stringValue == "selected_passages",
              try tool("cite_passage", ["snapshot_id": .string(selectedSnapshotID),
                                       "selection_context_id": .string(text.id)])["structuredContent"]["number"].intValue == 1,
              try tool("cite_passage", ["snapshot_id": .string(selectedSnapshotID),
                                       "page_index": .number(Double(secondPageIndex)),
                                       "quote": .string(secondQuote)])["structuredContent"]["number"].intValue == 1,
              try tool("cite_passage", ["snapshot_id": .string(selectedSnapshotID),
                                        "document_hash": .string(paper.fileHash),
                                        "page_index": .number(0),
                                        "quote": .string(quote)])["structuredContent"]["code"].stringValue == "selection_required" else {
            throw PaperDeskError.invalid("引用没有遵守仅选区的共享范围。")
        }
        model.scope = .document

        let archive: [String: JSONValue] = [
            "snapshot_id": .string(snapshotID),
            "question": .string("自检：引用如何归档"),
            "answer": .string("自检回答 ⟦1⟧ 与 ⟦2⟧。"),
            "source_context_ids": .array([]),
            "citations": .array([
                .object(["context_id": .string(firstCitation["citation_id"].stringValue ?? ""), "label": .string("1")]),
                .object(["context_id": .string(secondCitation["citation_id"].stringValue ?? ""), "label": .string("2")])
            ]),
            "idempotency_key": .string("self-check-citations-\(UUID().uuidString)")
        ]
        var mismatched = archive
        mismatched["answer"] = .string("自检回答 ⟦1⟧ 与 ⟦3⟧。")
        // An unmatched marker is intentionally kept as plain text with a
        // warning when no source can be resolved. Give this probe its own key
        // so the successful archive below is not treated as a conflicting
        // retry of the same request.
        mismatched["idempotency_key"] = .string("self-check-citations-mismatch-\(UUID().uuidString)")
        let mismatchedResult = try tool("save_discussion", mismatched)
        guard mismatchedResult["isError"].boolValue == false,
              mismatchedResult["structuredContent"]["saved"].boolValue == true,
              mismatchedResult["structuredContent"]["citation_warnings"].arrayValue?.contains(where: {
                  $0.stringValue?.contains("⟦3⟧") == true
              }) == true,
              model.discussion.last?.text == "自检回答 ⟦1⟧ 与 ⟦3⟧。",
              model.discussion.last?.citations?.map(\.label) == ["1"] else {
            throw PaperDeskError.invalid("无法保留未匹配的正文标记并显示引用核对提示。")
        }
        let saved = try tool("save_discussion", archive)["structuredContent"]
        guard saved["saved"].boolValue == true, let discussionID = saved["message_id"].stringValue else {
            throw PaperDeskError.invalid("带引用的讨论没有保存。")
        }
        let detail = try tool("get_discussion", ["discussion_id": .string(discussionID)])["structuredContent"]
        guard detail["citations"].arrayValue?.compactMap({ $0["label"].stringValue }) == ["1", "2"] else {
            throw PaperDeskError.invalid("讨论没有带回引用列表。")
        }

        // validate_write is a read-only form check.
        let missingForm = try tool("validate_write", ["tool": .string("save_discussion"),
                                                      "arguments": .object([:])])
        guard missingForm["structuredContent"]["valid"].boolValue == false,
              missingForm["structuredContent"]["missing"].arrayValue?.compactMap(\.stringValue) == ["answer"] else {
            throw PaperDeskError.invalid("写入前校验没有报告缺少的必填项。")
        }
        let validForm = try tool("validate_write", ["tool": .string("save_discussion"),
                                                    "arguments": .object(["answer": .string("ok")])])
        guard validForm["structuredContent"]["valid"].boolValue == true else {
            throw PaperDeskError.invalid("只填 answer 的固定表单没有通过校验。")
        }
        let trailingForm = try tool("validate_write", ["tool": .string("save_discussion"),
                                                        "arguments": .object([
                                                            "answer": .string("ok"),
                                                            "trailing_field": .string("unexpected")
                                                        ])])
        guard trailingForm["structuredContent"]["valid"].boolValue == false,
              trailingForm["structuredContent"]["unexpected"].arrayValue?.compactMap(\.stringValue) == ["trailing_field"] else {
            throw PaperDeskError.invalid("固定写入表单接受了未声明的尾随字段。")
        }

        // One-call citation anchors: the server resolves, numbers and saves
        // without the caller computing labels or supplying an idempotency key.
        let anchoredSaved = try tool("save_discussion", [
            "snapshot_id": .string(snapshotID),
            "question": .string("自检：一次性引用锚点"),
            "answer": .string("自检锚点回答 ⟦1⟧ 与 ⟦2⟧。"),
            "citation_anchors": .array([
                .object(["document_hash": .string(paper.fileHash), "page_index": .number(0), "quote": .string(quote)]),
                .object(["document_hash": .string(paper.fileHash), "page_index": .number(Double(secondPageIndex)), "quote": .string(secondQuote)])
            ])
        ])["structuredContent"]
        guard anchoredSaved["saved"].boolValue == true,
              let anchoredID = anchoredSaved["message_id"].stringValue else {
            throw PaperDeskError.invalid("一次性引用锚点没有保存讨论。")
        }
        let anchoredDetail = try tool("get_discussion", ["discussion_id": .string(anchoredID)])["structuredContent"]
        guard anchoredDetail["citations"].arrayValue?.compactMap({ $0["label"].stringValue }) == ["1", "2"] else {
            throw PaperDeskError.invalid("一次性引用锚点没有生成正确的引用编号。")
        }

        model.refreshDiscussion()
        guard let answer = model.discussion.last(where: { $0.role == .assistant }),
              answer.citations?.count == 2 else {
            throw PaperDeskError.invalid("阅读记录里的回答没有引用。")
        }
        guard let citations = answer.citations else { throw PaperDeskError.invalid("缺少测试出处。") }
        model.readAnswer(answer)
        settle()
        guard overlay.citationMarks.isEmpty else { throw PaperDeskError.invalid("阅读回答时自动点亮了原文。") }
        for citation in citations {
            model.showCitation(citation, in: answer)
            model.readAnswer(answer)
            settle()
            guard overlay.citationMarks.map(\.contextID) == [citation.contextID],
                  model.navigationRegions == overlay.citationMarks.first?.regions else {
                throw PaperDeskError.invalid("点击出处后没有单独显示所选原文。")
            }
        }
        model.readAnswer(PaperChatMessage(role: .assistant, text: "下一轮"))
        settle()
        guard overlay.citationMarks.isEmpty else { throw PaperDeskError.invalid("切换回答没有清除原文标注。") }
        let crop = page.bounds(for: .cropBox)
        let broad = try model.store.saveContext(ContextSnapshot(
            paperID: paper.id, documentHash: paper.fileHash, pageIndex: 0, pageLabel: "1", text: "旧版大框",
            regions: [PageRegion(pageIndex: 0, x: crop.minX, y: crop.minY, width: crop.width, height: crop.height)]))
        var previous = answer
        let oldSource = MessageCitation(contextID: broad.id, label: "3")
        previous.citations = citations + [oldSource]
        model.showAllCitations(for: previous)
        guard model.activeCitationMarks.count == 2 else { throw PaperDeskError.invalid("显示全部标注时未跳过旧版大框。") }
        model.showCitation(oldSource, in: previous)
        settle()
        guard model.navigationRequest == 0, model.navigationRegions.isEmpty, overlay.citationMarks.isEmpty else {
            throw PaperDeskError.invalid("旧版整页标注未降为页码跳转。")
        }
        pdfView.go(to: page)
        settle()
        model.showAllCitations(for: answer)
        settle()
        guard model.activeCitationMessageID == answer.id,
              overlay.citationMarks.count == 2,
              let mark = overlay.citationMarks.first,
              let region = mark.regions.first else {
            throw PaperDeskError.invalid("当前回答的引用没有显示在 PDF 上。")
        }
        let citationBox = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
        let citationScreen = overlay.convert(pdfView.convert(citationBox, from: page), from: pdfView)
        let citationShade = try paintSample(of: overlay, at: NSPoint(x: citationScreen.midX, y: citationScreen.midY))
        let citationBadge = try paintSample(of: overlay, at: NSPoint(x: citationScreen.minX + 3, y: citationScreen.maxY + 12))
        guard citationShade.alphaComponent > 0.05,
              citationBadge.alphaComponent > 0.5,
              citationBadge.greenComponent > citationBadge.redComponent else {
            throw PaperDeskError.invalid("引用没有使用与人工选区不同的青色标注。")
        }

        // Switching the active answer clears the previous group.
        model.clearCitationMarks()
        settle()
        guard overlay.citationMarks.isEmpty, model.activeCitationMessageID == nil else {
            throw PaperDeskError.invalid("关闭正文标注后仍显示引用。")
        }
        model.showAllCitations(for: answer)
        settle()

        // Clearing the human selections must not remove archived citations.
        model.clearSelections()
        settle()
        guard model.activeSelections.isEmpty,
              overlay.markedSelections.isEmpty,
              overlay.citationMarks.count == 2 else {
            throw PaperDeskError.invalid("清空选区影响了回答引用。")
        }
        undoManager.undo()
        settle()
        guard model.activeSelections == [first, text],
              overlay.markedSelections == [first, text],
              overlay.citationMarks.count == 2 else {
            throw PaperDeskError.invalid("撤销清空焦点没有恢复选区，或改变了答复引用。")
        }
        model.showSelection(first.context)
        settle()
        undoManager.undo()
        settle()
        guard model.activeSelections == [first],
              model.context?.id == first.id,
              overlay.citationMarks.count == 2 else {
            throw PaperDeskError.invalid("点击已有焦点后无法撤销最近创建的标记。")
        }
        guard abs(host.bounds.width - readerWidth) < 1 else {
            throw PaperDeskError.invalid("引用使关闭的右侧栏自动展开。")
        }
        print("PASS: the AI focus channel is gone and citations never enter the selection list")
        print("PASS: one answer's citations paint in teal, switch off with the answer, and survive clearing selections")
    }

    static func checkResponsiveZoom() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-zoom-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.pdf")
        try SamplePDF.create(at: source)
        guard let document = PDFDocument(url: source), let firstPage = document.page(at: 0),
              let secondPage = document.page(at: 1) else {
            throw PaperDeskError.invalid("缩放自检无法打开示例 PDF。")
        }

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 700),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let host = PDFReaderContainer(frame: NSRect(x: 0, y: 0, width: 680, height: 700))
        window.contentView = host
        host.pdfView.backgroundColor = NSColor.underPageBackgroundColor
        host.pdfView.displayMode = .singlePageContinuous
        host.pdfView.displayDirection = .vertical
        host.pdfView.displaysPageBreaks = true
        host.pdfView.pageBreakMargins = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        host.pdfView.autoScales = false
        host.pdfView.document = document

        // PDFKit performs some of its page layout on the next run-loop turn.
        // Keep this helper local so every resize assertion observes the same
        // settled state, just as a sidebar or a window drag would.
        func settle() {
            host.needsLayout = true
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded()
                host.pdfView.layoutDocumentView()
                host.pdfView.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
        }

        func resize(_ width: CGFloat, _ height: CGFloat) {
            host.setFrameSize(NSSize(width: width, height: height))
            window.setContentSize(NSSize(width: width, height: height))
            settle()
        }

        func horizontalScrollerIsVisible() -> Bool {
            guard let scrollView = host.pdfView.documentView?.enclosingScrollView else { return false }
            return scrollView.hasHorizontalScroller && scrollView.horizontalScroller?.isHidden == false
        }

        func checkFillsWidth(_ rect: CGRect, _ label: String) throws {
            let viewport = host.pdfView.documentView?.enclosingScrollView?.contentView().map {
                $0.convert($0.bounds, to: host.pdfView).width
            } ?? host.pdfView.bounds.width
            guard abs(rect.width - viewport) <= 3, !horizontalScrollerIsVisible() else {
                throw PaperDeskError.invalid("\(label) 的页面宽度 \(rect.width) 未贴合 PDF 区可用宽度 \(viewport)。")
            }
        }

        func pageRect(_ page: PDFPage) -> CGRect {
            host.pdfView.convert(page.bounds(for: .cropBox), from: page).standardized
        }

        func pageScale(_ page: PDFPage) -> CGFloat {
            let points = page.bounds(for: .cropBox)
            let displayed = pageRect(page)
            guard points.width > 0, points.height > 0 else { return 0 }
            // Width is the least ambiguous dimension in a continuous PDFView;
            // use height only as a fallback for unusual PDF page boxes.
            let widthScale = displayed.width / points.width
            let heightScale = displayed.height / points.height
            return widthScale.isFinite && widthScale > 0 ? widthScale : heightScale
        }

        func checkFinitePage(
            _ page: PDFPage,
            _ label: String,
            allowingVerticalOverflow: Bool = false,
            allowingHorizontalOverflow: Bool = false,
            requiringBalancedHorizontalMargins: Bool = false
        ) throws -> CGRect {
            let rect = pageRect(page)
            guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else {
                throw PaperDeskError.invalid("\(label) 的 PDF 页面几何无效。")
            }
            let bounds = host.pdfView.documentView?.enclosingScrollView?.contentView().map {
                $0.convert($0.bounds, to: host.pdfView)
            } ?? host.pdfView.bounds
            // Horizontal overflow is never expected: it makes the page look
            // clipped when the reading sidebar is opened. Vertical overflow
            // is allowed when another page is the current reading location.
            let horizontal = bounds.insetBy(dx: allowingHorizontalOverflow ? -80 : -2, dy: 0)
            guard allowingHorizontalOverflow || (rect.minX >= horizontal.minX && rect.maxX <= horizontal.maxX) else {
                let clip = host.pdfView.documentView?.enclosingScrollView?.contentView
                throw PaperDeskError.invalid("\(label) 的 PDF 页面超出阅读区域边界（页面 \(rect)，阅读区 \(bounds)，滚动区 \(String(describing: clip?.frame))）。")
            }
            if requiringBalancedHorizontalMargins {
                let leftMargin = rect.minX - bounds.minX
                let rightMargin = bounds.maxX - rect.maxX
                guard abs(leftMargin - rightMargin) <= 3 else {
                    throw PaperDeskError.invalid("\(label) 的 PDF 页面左右留白不对称（左 \(leftMargin)，右 \(rightMargin)）。")
                }
            }
            if !allowingVerticalOverflow {
                let vertical = bounds.insetBy(dx: 0, dy: -2)
                guard rect.minY >= vertical.minY, rect.maxY <= vertical.maxY else {
                    throw PaperDeskError.invalid("\(label) 的 PDF 页面垂直方向溢出阅读区域。")
                }
            }
            let overlayFrame = host.overlay.frame.standardized
            let hostBounds = host.bounds.standardized
            guard abs(overlayFrame.minX - hostBounds.minX) <= 1,
                  abs(overlayFrame.minY - hostBounds.minY) <= 1,
                  abs(overlayFrame.width - hostBounds.width) <= 1,
                  abs(overlayFrame.height - hostBounds.height) <= 1 else {
                throw PaperDeskError.invalid("\(label) 调整后框选覆盖层没有跟随阅读区域。")
            }
            return rect
        }

        // The reader's initial mode is fit-width. Set it explicitly as well
        // so this check remains meaningful when the container is constructed
        // outside SwiftUI, as it is in this offscreen test.
        host.setZoomMode(.fitWidth)
        settle()
        guard let scrollView = host.pdfView.documentView?.enclosingScrollView else {
            throw PaperDeskError.invalid("无法检查 PDF 的滚动条。")
        }
        scrollView.scrollerStyle = .legacy
        settle()
        guard !horizontalScrollerIsVisible() else { throw PaperDeskError.invalid("适合宽度时仍显示横向滚动条。") }
        // A horizontal track can synchronously resize the clip. Once the
        // window has settled this must not schedule another refit forever.
        final class IdleFrameCounter: @unchecked Sendable { var count = 0 }
        let idleFrames = IdleFrameCounter()
        let clipWatch = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
            object: scrollView.contentView, queue: .main) { _ in
                MainActor.assumeIsolated { idleFrames.count += 1 }
            }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.20))
        NotificationCenter.default.removeObserver(clipWatch)
        guard idleFrames.count < 10 else {
            throw PaperDeskError.invalid("窗口静置后 PDF 仍在反复调整滚动条。")
        }
        print("PASS: a stationary PDF stops adjusting the horizontal track")
        let initial = try checkFinitePage(
            firstPage, "初始适合宽度", allowingVerticalOverflow: true,
            requiringBalancedHorizontalMargins: true
        )
        try checkFillsWidth(initial, "初始适合宽度")
        let initialScale = pageScale(firstPage)
        guard initialScale.isFinite, initialScale > 0,
              initial.width <= host.pdfView.bounds.width + 2 else {
            throw PaperDeskError.invalid("默认适合宽度没有把 PDF 页面放入阅读区域。")
        }

        resize(431, 700)
        let narrow = try checkFinitePage(
            firstPage, "侧栏展开后的适合宽度", allowingVerticalOverflow: true,
            requiringBalancedHorizontalMargins: true
        )
        let narrowScale = pageScale(firstPage)
        try checkFillsWidth(narrow, "侧栏展开后的适合宽度")
        guard narrow.width < initial.width * 0.88, narrowScale < initialScale * 0.88 else {
            throw PaperDeskError.invalid("阅读区域变窄后，PDF 没有随宽度缩小。")
        }

        resize(941, 700)
        let wide = try checkFinitePage(
            firstPage, "侧栏收起后的适合宽度", allowingVerticalOverflow: true,
            requiringBalancedHorizontalMargins: true
        )
        let wideScale = pageScale(firstPage)
        try checkFillsWidth(wide, "侧栏收起后的适合宽度")
        guard wide.width > narrow.width * 1.35, wideScale > narrowScale * 1.35 else {
            throw PaperDeskError.invalid("阅读区域变宽后，PDF 没有随宽度放大。")
        }

        // Fit-page must react to the vertical space as well as the width.
        resize(680, 420)
        host.setZoomMode(.fitPage)
        host.pdfView.go(to: firstPage)
        settle()
        let shortPage = try checkFinitePage(firstPage, "较矮窗口的整页模式")
        guard !horizontalScrollerIsVisible() else { throw PaperDeskError.invalid("整页模式仍显示横向滚动条。") }
        let shortScale = pageScale(firstPage)
        guard shortScale.isFinite, shortScale > 0 else {
            throw PaperDeskError.invalid("较矮窗口的整页模式没有有效缩放比例。")
        }

        resize(680, 760)
        let tallPage = try checkFinitePage(firstPage, "较高窗口的整页模式")
        let tallScale = pageScale(firstPage)
        guard tallScale > shortScale * 1.08, tallPage.height > shortPage.height * 1.08 else {
            throw PaperDeskError.invalid("窗口变高后，整页模式没有利用新增的垂直空间。")
        }

        // Manual zoom is intentionally independent of later window changes.
        host.setZoomMode(.fixed(0.84))
        host.pdfView.go(to: secondPage)
        settle()
        let fixedScale = host.pdfView.scaleFactor
        guard !horizontalScrollerIsVisible() else { throw PaperDeskError.invalid("固定比例下整页可见时仍显示横向滚动条。") }
        let fixedPage = try checkFinitePage(
            secondPage, "手动缩放", allowingVerticalOverflow: true,
            allowingHorizontalOverflow: true
        )
        guard abs(fixedScale - 0.84) <= 0.03 else {
            throw PaperDeskError.invalid("手动缩放没有保留指定比例。")
        }
        let currentIndex = document.index(for: host.pdfView.currentPage ?? firstPage)
        guard currentIndex == 1 else {
            throw PaperDeskError.invalid("手动缩放前没有保持当前阅读页。")
        }
        let destinationBeforeResize = host.pdfView.currentDestination

        resize(460, 540)
        let resizedFixedPage = try checkFinitePage(
            secondPage, "调整窗口后的手动缩放", allowingVerticalOverflow: true,
            allowingHorizontalOverflow: true
        )
        let resizedFixedScale = host.pdfView.scaleFactor
        guard horizontalScrollerIsVisible() else { throw PaperDeskError.invalid("页面两侧超出阅读区时未显示横向滚动条。") }
        let resizedIndex = document.index(for: host.pdfView.currentPage ?? firstPage)
        guard abs(resizedFixedScale - fixedScale) <= 0.03,
              abs(resizedFixedPage.width - fixedPage.width) <= 3,
              resizedIndex == currentIndex else {
            throw PaperDeskError.invalid("窗口变化改变了手动缩放比例或当前阅读页。")
        }
        if let before = destinationBeforeResize,
           let after = host.pdfView.currentDestination,
           before.page === secondPage, after.page === secondPage,
           before.point.y.isFinite, after.point.y.isFinite,
           abs(before.point.y - after.point.y) > 24 {
            throw PaperDeskError.invalid("窗口变化后当前阅读页的垂直阅读位置发生了跳动。")
        }

        // Returning to fit-width must release the fixed scale and use the new
        // reading-area width again.
        host.setZoomMode(.fitWidth)
        settle()
        guard !horizontalScrollerIsVisible() else { throw PaperDeskError.invalid("恢复适合宽度时未收起横向滚动条。") }
        let restored = try checkFinitePage(secondPage, "恢复适合宽度", allowingVerticalOverflow: true)
        guard host.pdfView.scaleFactor > resizedFixedScale * 0.75,
              restored.width < host.pdfView.bounds.width + 2,
              document.index(for: host.pdfView.currentPage ?? firstPage) == currentIndex else {
            throw PaperDeskError.invalid("恢复适合宽度后没有重新适应阅读区域或丢失当前阅读页。")
        }

        print("PASS: fit-width, fit-page, fixed zoom, viewport anchors, and horizontal scroller visibility")
        try checkDiscussionZoomShortcut()
    }

    private static func checkDiscussionZoomShortcut() throws {
        let suite = "paperdesk-discussion-zoom-" + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (model, _) = try projectFixture(at: directory)
        model.cancelProjectNamePrompt()
        let question = "What does the formula mean?"
        let answer = #"""
        Consider the phase $E t$.

        $$
        \frac{E}{2}
        $$
        """#
        guard let preferences = UserDefaults(suiteName: suite),
              model.saveManualDiscussion(question: question, answer: answer,
                                         attachSelections: false, sharedWithAI: false),
              let answerID = model.discussion.last(where: { $0.role == .assistant })?.id else {
            throw PaperDeskError.invalid("Could not prepare the archived conversation for the zoom check.")
        }
        defer { preferences.removePersistentDomain(forName: suite) }
        let application = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 740),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: ReaderView(model: model).defaultAppStorage(preferences))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)

        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            hosting.layoutSubtreeIfNeeded()
        }
        func findReply(_ source: String, in view: NSView) -> LatexTextView? {
            if let reply = view as? LatexTextView, reply.copySource == source, !reply.string.isEmpty { return reply }
            return view.subviews.lazy.compactMap { findReply(source, in: $0) }.first
        }
        func textSize(for source: String) -> CGFloat? {
            let text = findReply(source, in: hosting)?.textStorage
            return (text?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize
        }
        func inlineMathHeight() -> CGFloat? {
            guard let text = findReply(answer, in: hosting)?.textStorage else { return nil }
            var height: CGFloat?
            text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                if let cell = (value as? NSTextAttachment)?.attachmentCell {
                    height = cell.cellSize().height
                    stop.pointee = true
                }
            }
            return height
        }
        func sendKey(_ characters: String, _ flags: NSEvent.ModifierFlags = .command, _ keyCode: UInt16 = 24) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: keyCode) else {
                throw PaperDeskError.invalid("Unable to create a discussion zoom key event.")
            }
            application.sendEvent(event)
            settle()
        }
        func findPane(_ target: ReaderZoomKeyboard.Target, in view: NSView) -> ReaderZoomKeyboard.KeyView? {
            if let pane = view as? ReaderZoomKeyboard.KeyView, pane.target == target { return pane }
            return view.subviews.lazy.compactMap { findPane(target, in: $0) }.first
        }
        func postPointer(_ type: NSEvent.EventType, at point: NSPoint) throws {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw PaperDeskError.invalid("Unable to create a pane pointer event.")
            }
            application.postEvent(event, atStart: false)
        }
        func dispatchPointerEvents() {
            let deadline = Date().addingTimeInterval(0.1)
            while let event = application.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                application.sendEvent(event)
            }
            settle()
        }
        func clickPane(_ target: ReaderZoomKeyboard.Target) throws {
            guard let pane = findPane(target, in: hosting) else {
                throw PaperDeskError.invalid("Could not locate the pane's clickable zoom region.")
            }
            let area = pane.bounds.intersection(pane.visibleRect)
            guard !area.isEmpty else { throw PaperDeskError.invalid("The zoom region was clipped.") }
            let point = pane.convert(NSPoint(x: area.minX + 9, y: area.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                try postPointer(type, at: point)
            }
            dispatchPointerEvents()
        }

        settle()
        model.recordDisplayedPDFScale(1)
        try sendKey("=", .command)
        guard preferences.integer(forKey: "paperdesk.discussionZoomStep") == 0, model.zoomMode == .fixed(1.15) else {
            let pane = findPane(.pdf, in: hosting)
            throw PaperDeskError.invalid("The shortcut missed the PDF (mode \(model.zoomMode), zone \(String(describing: pane?.visibleRect)), attached \(pane?.window === window)).")
        }
        try sendKey("0", .command, 29)
        model.goalDiscussionNavigationID = answerID
        settle()
        guard let initialQuestion = textSize(for: question), let initialAnswer = textSize(for: answer),
              let initialMath = inlineMathHeight() else {
            throw PaperDeskError.invalid("Could not locate the archived question, answer and inline formula.")
        }
        try sendKey("+", [.command, .control])
        guard textSize(for: answer) == initialAnswer else {
            throw PaperDeskError.invalid("An unrelated key combination resized the discussion.")
        }
        try sendKey("+", [.command, .shift])
        guard (textSize(for: question) ?? 0) > initialQuestion, (textSize(for: answer) ?? 0) > initialAnswer,
              (inlineMathHeight() ?? 0) > initialMath, model.zoomMode == .fitWidth else {
            throw PaperDeskError.invalid("The shortcut missed the active discussion (step \(preferences.integer(forKey: "paperdesk.discussionZoomStep")), question \(textSize(for: question) ?? 0) vs \(initialQuestion), answer \(textSize(for: answer) ?? 0) vs \(initialAnswer), inline math \(inlineMathHeight() ?? 0) vs \(initialMath), PDF \(model.zoomMode)).")
        }
        let enlargedAnswer = textSize(for: answer)
        try clickPane(.pdf)
        model.recordDisplayedPDFScale(1)
        try sendKey("+", [.command, .shift])
        guard model.zoomMode == .fixed(1.15), textSize(for: answer) == enlargedAnswer else {
            throw PaperDeskError.invalid("Clicking the PDF did not make the shared shortcut zoom only the PDF.")
        }
        try sendKey("0", .command, 29)
        guard model.zoomMode == .fitWidth, textSize(for: answer) == enlargedAnswer else {
            throw PaperDeskError.invalid("Command-zero did not reset the active PDF independently of discussion.")
        }
        try clickPane(.discussion)
        try sendKey("=")
        try sendKey("+", [.command, .numericPad], 69)
        try sendKey("-", .command, 27)
        guard preferences.integer(forKey: "paperdesk.discussionZoomStep") == 2 else {
            throw PaperDeskError.invalid("The alternate zoom keys did not change the discussion font step.")
        }
        try sendKey("0", .command, 29)
        guard textSize(for: question) == initialQuestion, textSize(for: answer) == initialAnswer,
              inlineMathHeight() == initialMath else {
            throw PaperDeskError.invalid("Command-zero did not restore the discussion font and formula to their original size.")
        }
        let line = "就你的目标而言，先核对适用范围。"
        let source = "正文 $E$。\n\n" + line
        let styled = NSHostingView(rootView: LatexText(source: source, bodyFont: InspectorText.serifNS(16),
                                                      stylesReadingGuidance: true).frame(width: 280))
        styled.frame.size = styled.fittingSize
        styled.layoutSubtreeIfNeeded()
        func textViews(_ parent: NSView) -> [LatexTextView] {
            if let view = parent as? LatexTextView { return [view] }
            return parent.subviews.flatMap(textViews)
        }
        let parts = textViews(styled)
        guard parts.count == 2, parts.allSatisfy({ $0.copySource == source }),
              let guidance = parts.first(where: { $0.string.contains(line) }),
              let regular = parts.first(where: { $0.string.contains("正文") }),
              !regular.string.contains(line),
              let smaller = guidance.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
              let normal = regular.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
              smaller.pointSize < normal.pointSize else {
            throw PaperDeskError.invalid("阅读建议没有随原答显示一次，或复制内容、字号不正确。")
        }
        print("PASS: inline guidance appears once, in smaller type, with the complete original copy source")
        let displayedFormula = #"$$\frac{E}{2}$$"#
        func displayHeight(at size: CGFloat) -> CGFloat {
            let formula = LatexText(source: displayedFormula, bodyFont: InspectorText.serifNS(size))
            return NSHostingView(rootView: formula.frame(width: 220)).fittingSize.height
        }
        guard displayHeight(at: 20) > displayHeight(at: 16) else {
            throw PaperDeskError.invalid("Display formulas did not grow with the discussion body font.")
        }
        func findDivider(in view: NSView) -> ReaderInspectorDivider.DividerView? {
            if let divider = view as? ReaderInspectorDivider.DividerView { return divider }
            return view.subviews.lazy.compactMap { findDivider(in: $0) }.first
        }
        func findPDF(in view: NSView) -> PDFView? {
            if let container = view as? PDFReaderContainer { return container.pdfView }
            return view.subviews.lazy.compactMap { findPDF(in: $0) }.first
        }
        guard let pdf = findPDF(in: hosting), let divider = findDivider(in: hosting) else {
            throw PaperDeskError.invalid("Could not find the PDF and its divider for the live resize check.")
        }
        model.zoomMode = .fixed(1.8)
        settle()
        let oldWidth = pdf.bounds.width
        let border = divider.convert(NSPoint(x: divider.bounds.midX, y: divider.bounds.midY), to: nil)
        let firstMove = NSPoint(x: border.x - 23, y: border.y)
        let moved = NSPoint(x: border.x - 67, y: border.y)
        divider.mouseDown(with: try dragEvent(.leftMouseDown, at: border, in: window))
        divider.mouseDragged(with: try dragEvent(.leftMouseDragged, at: firstMove, in: window))
        settle()
        let intermediateWidth = pdf.bounds.width
        let intermediateScale = pdf.scaleFactor
        divider.mouseDragged(with: try dragEvent(.leftMouseDragged, at: moved, in: window))
        settle()
        let interim = "\(model.zoomMode), PDF width \(oldWidth) → \(intermediateWidth) → \(pdf.bounds.width), scale \(pdf.scaleFactor)"
        let fittedDuringDrag = model.zoomMode == .fitWidth && intermediateWidth < oldWidth - 15
            && pdf.bounds.width < intermediateWidth - 25 && pdf.scaleFactor < intermediateScale
        divider.mouseUp(with: try dragEvent(.leftMouseUp, at: moved, in: window))
        settle()
        guard fittedDuringDrag else {
            throw PaperDeskError.invalid("The sidebar divider did not resize the PDF in fit-width mode before mouse-up (\(interim)).")
        }
        // Exercise the real reply card with a long answer, not a synthetic
        // button. Clicking in the fade must expand the reply without lighting
        // up sources or touching the feedback controls below it.
        var expandedIDs: Set<String> = []
        let mixed = #"⟦1⟧ ⟦2⟧ $\sqrt[}x$ $x+1$ "#
        var reply = PaperChatMessage(role: .assistant, text: mixed + String(repeating: "逐项积分后再比较两个结果。", count: 35))
        let sample = MessageCitation(contextID: "sample", label: "1", pageLabel: "7")
        reply.citations = [sample, sample, MessageCitation(contextID: "other", label: "1"),
                           MessageCitation(contextID: "unique", label: "2")]
        let card = NSHostingView(rootView: DiscussionTurn(
            message: reply, conversationID: "test", model: model,
            expandedMessageIDs: Binding(get: { expandedIDs }, set: { expandedIDs = $0 }), discussionZoom: 1)
            .frame(width: 360).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        window.contentView = card
        settle()
        guard let preview = findReply(reply.text, in: card) else {
            throw PaperDeskError.invalid("没有找到折叠的回答正文。")
        }
        guard preview.string.contains("⟦1⟧"), !preview.string.contains("⟦2⟧"),
              preview.string.contains(#"$\sqrt[}x$"#), !preview.string.contains("$x+1$") else {
            throw PaperDeskError.invalid("冲突的引用、异常公式或相邻的正常内容显示错误。")
        }
        let top = preview.convert(NSPoint(x: preview.bounds.midX, y: preview.bounds.minY), to: nil)
        let bottom = top.y - 110
        // The test card is transparent. Check both sides of the button in
        // window coordinates so an uncovered bottom edge fails even between lines.
        let textFrame = preview.convert(preview.bounds, to: nil)
        for x in [textFrame.minX + 10, textFrame.maxX - 10] {
            let point = card.convert(NSPoint(x: x, y: bottom + 2), from: nil)
            guard try paintSample(of: card, at: point).alphaComponent > 0.98 else {
                throw PaperDeskError.invalid("回答折叠区底部的渐隐没有完全遮住正文。")
            }
        }
        print("PASS: the collapsed reply fade is opaque on both sides of the button at the bottom edge")
        let fade = NSPoint(x: top.x, y: bottom + 16)
        try postPointer(.leftMouseDown, at: fade)
        try postPointer(.leftMouseUp, at: fade)
        dispatchPointerEvents()
        guard expandedIDs == [reply.id], model.activeCitationMarks.isEmpty else {
            throw PaperDeskError.invalid("点击正文底部渐隐处没有正确展开回答。")
        }
        print("PASS: the centered button in the reply fade expands the answer without activating sources")
        print("PASS: the zoom shortcuts resize archived questions, answers and formulas separately from the PDF")
        print("PASS: dragging the sidebar divider re-enables fit-width and resizes the PDF live")
    }

    private static func paintSample(of view: NSView, at point: NSPoint) throws -> NSColor {
        let sample = NSRect(x: floor(point.x), y: floor(point.y), width: 2, height: 2)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: sample) else {
            throw PaperDeskError.invalid("无法检查框选预览的颜色。")
        }
        view.cacheDisplay(in: sample, to: bitmap)
        guard let color = bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB) else {
            return .clear
        }
        return color
    }

    private static func dragEvent(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        guard let event = NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        ) else {
            throw PaperDeskError.invalid("无法创建框选检查事件。")
        }
        return event
    }

    static func run() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-selfcheck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.pdf")
        try SamplePDF.create(at: source)
        guard let originalPDF = PDFDocument(url: source), let originalPage = originalPDF.page(at: 0) else {
            throw PaperDeskError.invalid("无法准备原有批注自检。")
        }
        let originalMark = PDFAnnotation(bounds: CGRect(x: 120, y: 90, width: 20, height: 20), forType: .text, withProperties: nil)
        originalMark.contents = "Existing PDF comment"
        originalPage.addAnnotation(originalMark)
        guard originalPDF.write(to: source) else { throw PaperDeskError.invalid("无法准备原有 PDF 批注。") }
        let library = directory.appendingPathComponent("library")
        let store = try LibraryStore(rootURL: library)
        let model = try AppModel(store: store)
        model.openPDF(url: source)
        guard let document = model.document, let paper = model.selectedPaper,
              let selection = document.findString("Hermitian operator", withOptions: .caseInsensitive).first else {
            throw PaperDeskError.invalid("导入或PDF文字提取失败。")
        }
        model.captureSelection(selection, document: document)
        guard let context = model.context else { throw PaperDeskError.invalid("选区未保存。") }
        let connector = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        guard paper.projectName == "source" else { throw PaperDeskError.invalid("导入时没有把文件标题保存为默认项目名。") }
        try store.setProjectName(paperID: paper.id, name: "Source Project")
        let namedPaper = try store.paper(id: paper.id)
        guard namedPaper.effectiveProjectName == "Source Project" else { throw PaperDeskError.invalid("项目名没有正确保存或读取。") }
        let project = try CodexPaperProject.create(paper: namedPaper, projectName: namedPaper.effectiveProjectName,
                                                   library: store.rootURL, connector: connector)
        guard project.lastPathComponent.hasPrefix("Source-Project-") else { throw PaperDeskError.invalid("项目文件夹没有使用项目名。") }
        model.refreshLibrary()
        model.refreshCodexProjectStatus()
        let service = ReaderTools(model: model)
        func rawTool(_ name: String, _ args: [String: JSONValue] = [:], expectError: Bool = false) throws -> JSONValue {
            let response = service.handle(BridgeRequest(method: name, arguments: .object(args)))
            guard let result = response.result, (result["isError"].boolValue ?? false) == expectError else {
                throw PaperDeskError.invalid("工具检查失败：\(name)")
            }
            return result
        }
        func tool(_ name: String, _ args: [String: JSONValue] = [:], expectError: Bool = false) throws -> JSONValue {
            try rawTool(name, args, expectError: expectError)["structuredContent"]
        }
        let status = try tool("reading_status")
        guard status["context_id"].stringValue == context.id else { throw PaperDeskError.invalid("当前选区身份不匹配。") }
        let capture = try tool("get_context", ["context_id": .string(context.id)])
        guard capture["text"].stringValue?.contains("Hermitian") == true else { throw PaperDeskError.invalid("选区内容不匹配。") }
        // Exercise both temporary restrictions and full-document access.
        model.scope = .document
        let frozen = try tool("capture_reading_state")
        let readImage: [String: JSONValue] = [
            "snapshot_id": frozen["snapshot_id"], "page_index": .number(0),
            "quote": .string("Let H be a Hermitian operator")
        ]
        let beforeRead = model.navigationSerial
        let response = try rawTool("read_page_region", readImage)
        let locator = response["structuredContent"]["citation_locator"]
        guard let block = response["content"].arrayValue?.first(where: { $0["type"].stringValue == "image" }),
              let encoded = block["data"].stringValue, let bytes = Data(base64Encoded: encoded),
              let bitmap = NSBitmapImageRep(data: bytes), bitmap.pixelsWide > 100, bitmap.pixelsHigh > 20,
              locator["page_index"].intValue == 0, locator["quote"] == readImage["quote"],
              locator["region"] == .null,
              model.navigationSerial == beforeRead, model.context?.id == context.id,
              let imageSnapshot = frozen["snapshot_id"].stringValue,
              try store.snapshotCitations(snapshotID: imageSnapshot).isEmpty else {
            throw PaperDeskError.invalid("原文图像缺失、无法复用坐标，或读取时改变了选区与引用。")
        }
        var exactRegion = readImage
        exactRegion["quote"] = nil
        exactRegion["region"] = response["structuredContent"]["region"]
        let smallPreview = try tool("read_page_region", exactRegion)
        let fullPreview = try tool("read_page_region", ["snapshot_id": frozen["snapshot_id"], "page_index": .number(0)])
        guard smallPreview["citation_locator"]["region"] == exactRegion["region"],
              fullPreview["citation_locator"] == .null else {
            throw PaperDeskError.invalid("整页预览和局部预览没有区分可用的引用位置。")
        }
        var fullRegion = exactRegion
        fullRegion["region"] = fullPreview["region"]
        _ = try rawTool("cite_passage", fullRegion, expectError: true)
        guard try store.snapshotCitations(snapshotID: imageSnapshot).isEmpty else {
            throw PaperDeskError.invalid("整页预览被保存为引用。")
        }
        var badRegion = readImage
        badRegion["region"] = exactRegion["region"]
        _ = try rawTool("read_page_region", badRegion, expectError: true)
        _ = try rawTool("read_page_region", ["snapshot_id": .string("missing"), "page_index": .number(0)], expectError: true)
        _ = try rawTool("read_page_region", ["snapshot_id": frozen["snapshot_id"], "page_index": .number(999)], expectError: true)
        _ = try tool("read_pages", ["paper_id": .string(paper.id), "page_indices": .array([.number(0)])])
        model.scope = .selection
        _ = try rawTool("read_page_region", readImage, expectError: true)
        _ = try tool("read_pages", ["paper_id": .string(paper.id), "page_indices": .array([.number(0)])], expectError: true)
        model.scope = .page
        _ = try rawTool("read_page_region", ["snapshot_id": frozen["snapshot_id"],
                                             "page_index": .number(Double(model.currentPageIndex))])
        _ = try rawTool("read_page_region", ["snapshot_id": frozen["snapshot_id"], "page_index": .number(1)], expectError: true)
        model.recordDisplayedPage(1)
        _ = try rawTool("read_page_region", readImage, expectError: true)
        _ = try rawTool("read_page_region", ["snapshot_id": frozen["snapshot_id"], "page_index": .number(1)], expectError: true)
        model.recordDisplayedPage(0)
        print("PASS: read-only formula images preserve the focus and obey current-page and selection permissions")
        _ = try tool("read_pages", ["paper_id": .string(paper.id), "page_indices": .array([.number(Double(model.currentPageIndex))])])
        _ = try tool("read_pages", ["paper_id": .string(paper.id), "page_indices": .array([.number(2)])], expectError: true)
        model.scope = .document
        _ = try tool("read_pages", ["paper_id": .string(paper.id), "page_indices": .array([.number(0), .number(1)])])
        let args: [String: JSONValue] = ["context_ids": .array([.string(context.id)]), "content": .string("自检笔记：Hermitian 条件需要对照原文核验。"), "idempotency_key": .string("selfcheck-save-1")]
        let first = try tool("submit_note_draft", args), second = try tool("submit_note_draft", args)
        guard first["note_id"].stringValue == second["note_id"].stringValue, try store.notes(paperID: paper.id).count == 1 else {
            throw PaperDeskError.invalid("重复保存产生了多条笔记。")
        }
        var changedArgs = args; changedArgs["content"] = .string("另一份内容")
        _ = try tool("submit_note_draft", changedArgs, expectError: true)
        // Accept the AI draft so it becomes visible to list_notes.
        guard let draftNote = try store.notes(paperID: paper.id).first(where: { $0.id == first["note_id"].stringValue }),
              model.updateNote(draftNote, content: draftNote.content, status: "accepted") else {
            throw PaperDeskError.invalid("AI 笔记草稿无法确认。")
        }
        let manual = ReadingNote(paperID: paper.id, contextID: context.id, pageIndex: context.pageIndex, pageLabel: context.pageLabel, content: "私人笔记")
        _ = try store.insertNote(manual)
        let hidden = try tool("list_notes", ["paper_id": .string(paper.id)])
        guard hidden["notes"].arrayValue?.count == 1 else { throw PaperDeskError.invalid("默认笔记分享范围无效。") }
        model.shareNotesWithAI = true
        let shared = try tool("list_notes", ["paper_id": .string(paper.id)])
        guard shared["notes"].arrayValue?.count == 2 else { throw PaperDeskError.invalid("笔记分享开关无效。") }

        // Reading goals and notes are mirrored into the paper project as
        // human-readable Markdown; writes go through MCP, not the files.
        let goalText = "自检阅读目标：核对 Hermitian 条件与时间演化。"
        let goalResult = try tool("set_reading_goal", ["goal": .string(goalText)])
        guard goalResult["reading_goal"].stringValue == goalText,
              let goalFile = try? String(contentsOf: project.appendingPathComponent("reading-goal.md"), encoding: .utf8),
              goalFile.contains(goalText) else {
            throw PaperDeskError.invalid("set_reading_goal 没有写入阅读目标镜像。")
        }
        guard let notesFile = try? String(contentsOf: project.appendingPathComponent("notes.md"), encoding: .utf8),
              notesFile.contains("自检笔记") else {
            throw PaperDeskError.invalid("笔记没有写入项目镜像。")
        }

        // Exercise the formula path with the same crop renderer used by the
        // UI. The stored PNG must decode locally and be returned as an image
        // block by get_context, not just be advertised by metadata.
        guard let firstPage = document.page(at: 0) else { throw PaperDeskError.invalid("公式自检页面不存在。") }
        let formulaBounds = CGRect(x: 36, y: 510, width: 540, height: 70)
        let formulaImage = try PDFRegionRenderer.render(page: firstPage, bounds: formulaBounds)
        guard CGImageSourceCreateWithData(formulaImage as CFData, nil) != nil else {
            throw PaperDeskError.invalid("公式 PNG 无法解码。")
        }
        model.captureRegion(pageIndex: 0, bounds: formulaBounds, imageData: formulaImage)
        guard let formulaContext = model.context, formulaContext.imageRelativePath != nil else {
            throw PaperDeskError.invalid("公式区域未保存。")
        }
        let imageURL = store.rootURL.appendingPathComponent(formulaContext.imageRelativePath ?? "")
        guard FileManager.default.fileExists(atPath: imageURL.path),
              CGImageSourceCreateWithURL(imageURL as CFURL, nil) != nil else {
            throw PaperDeskError.invalid("公式 PNG 文件未保存或无法解码。")
        }
        let imageResult = try rawTool("get_context", ["context_id": .string(formulaContext.id), "include_image": .bool(true)])
        let hasImageBlock = imageResult["content"].arrayValue?.contains(where: {
            $0["type"].stringValue == "image" && !($0["data"].stringValue ?? "").isEmpty
        }) == true
        guard hasImageBlock else { throw PaperDeskError.invalid("get_context 没有返回公式图片。") }

        let formulaNoteContent = "自检公式批注：检查本征态方程。"
        guard let formulaSelection = model.activeSelections.first(where: { $0.id == formulaContext.id }) else {
            throw PaperDeskError.invalid("公式选区没有加入当前焦点。")
        }
        guard model.saveManualPDFAnnotation(content: formulaNoteContent, paperID: paper.id,
                                            pageIndex: formulaContext.pageIndex, selections: [formulaSelection]),
              let formulaNote = model.notes.first(where: { $0.content == formulaNoteContent && $0.kind == "annotation" }) else {
            throw PaperDeskError.invalid(model.errorMessage ?? "无法写入人工公式批注。")
        }
        let managedSource = store.pdfURL(for: paper)
        let sourceBeforeExport = try Data(contentsOf: managedSource)
        let annotatedURL = directory.appendingPathComponent("annotated.pdf")
        try model.writeAnnotatedPDF(to: annotatedURL)
        guard let exported = PDFDocument(url: annotatedURL),
              let exportedPage = exported.page(at: formulaContext.pageIndex),
              exportedPage.annotations.contains(where: { $0.contents == formulaNoteContent }) else {
            throw PaperDeskError.invalid("人工公式批注没有进入 PDF 导出。")
        }
        let approvedContent = formulaNoteContent + " 已核对。"
        guard model.updateNote(formulaNote, content: approvedContent) else {
            throw PaperDeskError.invalid(model.errorMessage ?? "无法更新公式批注。")
        }
        let editedURL = store.annotatedPDFURL(for: paper)
        let editedBytes = try Data(contentsOf: editedURL)
        model.openPaper(paper)
        guard model.pdfAnnotationNoteIDs.contains(formulaNote.id),
              model.activeSelections.contains(where: { $0.id == formulaContext.id }),
              model.document?.page(at: 0)?.annotations.contains(where: { $0.contents == approvedContent }) == true else {
            throw PaperDeskError.invalid("重新打开文献时，批注或原选区未恢复。")
        }
        guard try Data(contentsOf: managedSource) == sourceBeforeExport else {
            throw PaperDeskError.invalid("导出批注时改写了资料库原始 PDF。")
        }
        guard let annotated = PDFDocument(url: editedURL),
              let annotatedPage = annotated.page(at: formulaContext.pageIndex) else {
            throw PaperDeskError.invalid("批注 PDF 无法重新打开。")
        }
        let annotations = annotatedPage.annotations
        guard annotations.contains(where: {
            $0.type == "Highlight" && ($0.contents ?? "") == approvedContent
        }), annotations.contains(where: {
            guard $0.type == "Text", $0.contents == approvedContent,
                  let color = $0.color.usingColorSpace(.sRGB) else { return false }
            return color.redComponent > color.blueComponent
        }), annotations.contains(where: { $0.contents == "Existing PDF comment" }) else {
            throw PaperDeskError.invalid("批注 PDF 缺少公式高亮或人工评论。")
        }
        guard !model.writeNoteToPDF(formulaNote, content: "过期批注") else {
            throw PaperDeskError.invalid("过期批注覆盖了新版本。")
        }
        guard try Data(contentsOf: editedURL) == editedBytes else {
            throw PaperDeskError.invalid("保存过期记录时未恢复 PDF。")
        }
        guard let secondPage = model.document?.page(at: 1) else { throw PaperDeskError.invalid("缺少第二页。") }
        model.captureRegion(pageIndex: 1, bounds: formulaBounds, imageData: try PDFRegionRenderer.render(page: secondPage, bounds: formulaBounds))
        let capturedSelections = model.activeSelections
        model.clearSelections()
        let temporaryComment = "批注编辑删除自检"
        guard model.saveManualPDFAnnotation(content: temporaryComment, paperID: paper.id,
                                           pageIndex: 1, selections: capturedSelections),
              let manualMark = model.notes.first(where: { $0.content == temporaryComment }),
              model.document?.page(at: 0)?.annotations.contains(where: { $0.contents == temporaryComment }) == true,
              model.document?.page(at: 0)?.annotations.contains(where: {
                  guard $0.type == "Text", $0.contents == temporaryComment,
                        let color = $0.color.usingColorSpace(.sRGB) else { return false }
                  return color.redComponent > color.blueComponent
              }) == true,
              model.document?.page(at: 1)?.annotations.contains(where: { $0.contents == temporaryComment }) == true,
              model.updateNote(manualMark, content: "更新后的 PDF 批注"),
              let rewritten = model.notes.first(where: { $0.id == manualMark.id }),
              model.document?.page(at: 1)?.annotations.contains(where: { $0.contents == rewritten.content }) == true,
              model.document?.page(at: 1)?.annotations.contains(where: { $0.contents == temporaryComment }) == false,
              model.deleteNote(rewritten),
              model.pdfAnnotationNoteIDs.contains(formulaNote.id), !model.pdfAnnotationNoteIDs.contains(rewritten.id),
              model.document?.page(at: 0)?.annotations.contains(where: { $0.contents == "Existing PDF comment" }) == true else {
            throw PaperDeskError.invalid(model.errorMessage ?? "多页 PDF 批注的添加、编辑或删除失败。")
        }
        let pageComment = "没有选区时写入指定页"
        guard model.saveManualPDFAnnotation(content: pageComment, paperID: paper.id, pageIndex: 2, selections: []),
              let pageNote = model.notes.first(where: { $0.content == pageComment }),
              model.document?.page(at: 2)?.annotations.contains(where: { $0.type == "Text" && $0.contents == pageComment }) == true,
              model.document?.page(at: 2)?.annotations.contains(where: { $0.type == "Highlight" && $0.contents == pageComment }) == false,
              model.deleteNote(pageNote) else {
            throw PaperDeskError.invalid(model.errorMessage ?? "没有选区时未能在指定页写入手动批注。")
        }
        try model.writeAnnotatedPDF(to: annotatedURL)
        guard try Data(contentsOf: annotatedURL) == Data(contentsOf: editedURL) else {
            throw PaperDeskError.invalid("导出的 PDF 与正在使用的批注文件不一致。")
        }
        var rejectedSourceAlias = false
        do {
            try model.writeAnnotatedPDF(to: managedSource)
        } catch {
            rejectedSourceAlias = true
        }
        guard rejectedSourceAlias else { throw PaperDeskError.invalid("批注导出允许覆盖原始 PDF。") }

        try store.updateReadingPosition(paperID: paper.id, pageIndex: 2)
        let reopened = try LibraryStore(rootURL: library)
        guard try reopened.paper(id: paper.id).lastPageIndex == 2, try reopened.notes(paperID: paper.id).count == 3 else {
            throw PaperDeskError.invalid("重启恢复检查失败。")
        }
        guard try reopened.exportMarkdown(paperID: paper.id).contains("Hermitian") else { throw PaperDeskError.invalid("笔记导出失败。") }
        let backup = directory.appendingPathComponent("backup")
        try reopened.backup(to: backup)
        let restored = try LibraryStore(rootURL: backup)
        guard try restored.notes(paperID: paper.id).count == 3,
              try Data(contentsOf: restored.annotatedPDFURL(for: paper)) == Data(contentsOf: editedURL),
              FileManager.default.fileExists(atPath: restored.pdfURL(for: paper).path) else { throw PaperDeskError.invalid("备份恢复检查失败。") }
        print("PASS: PDF import, selection, formula images, on-disk PDF comments and highlights, edit/delete, stale-edit rollback, export, source protection, note scopes, reopen and backup")
    }

    static func checkChatStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-chat-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.pdf")
        try SamplePDF.create(at: source)
        let root = directory.appendingPathComponent("library")
        let store = try LibraryStore(rootURL: root)
        let paper = try store.importPDF(from: source, title: "Sample paper", pageCount: 3)
        let question = PaperChatMessage(role: .user, text: "What assumptions enter equation (3)?")
        let answer = PaperChatMessage(role: .assistant, text: "The Hamiltonian is time independent.")
        let session = PaperChatSession(readingInstructions: "核对时间演化公式", threadID: "synthetic-session",
                                       messages: [question, answer])
        try store.saveChatSession(session, paperID: paper.id)
        let localComment = "Still stuck on the transition.\nCheck the second line."
        try store.setAnswerFeedback(paperID: paper.id, answerID: answer.id, rating: .helpful, comment: "")
        try store.setAnswerFeedback(paperID: paper.id, answerID: answer.id, rating: .blocked, comment: localComment)
        guard (try? store.setAnswerFeedback(paperID: paper.id, answerID: question.id, rating: .blocked, comment: "")) == nil,
              (try? store.setAnswerFeedback(paperID: "different-paper", answerID: answer.id, rating: .helpful, comment: "")) == nil,
              (try? store.setAnswerFeedback(paperID: paper.id, answerID: answer.id, rating: .blocked, comment: String(repeating: "a", count: 501))) == nil,
              try !store.exportMarkdown(paperID: paper.id).contains(localComment) else {
            throw PaperDeskError.invalid("私有反馈关联到了无效记录、超过长度上限或进入了阅读导出。")
        }
        let reopened = try LibraryStore(rootURL: root)
        let ratings = try reopened.answerFeedback(paperID: paper.id)
        guard ratings.count == 1, ratings[answer.id]?.rating == .blocked, ratings[answer.id]?.comment == localComment else {
            throw PaperDeskError.invalid("重新打开后未保留最新反馈。")
        }
        guard try reopened.chatSession(paperID: paper.id) == session,
              try reopened.chatSession(paperID: "different-paper").messages.isEmpty else {
            throw PaperDeskError.invalid("没有按文献分别保存对话和阅读目标。")
        }
        let backup = directory.appendingPathComponent("backup")
        try reopened.backup(to: backup)
        let restored = try LibraryStore(rootURL: backup)
        guard try restored.chatSession(paperID: paper.id) == session,
              try restored.answerFeedback(paperID: paper.id)[answer.id]?.comment == localComment else {
            throw PaperDeskError.invalid("备份没有保存文献对话。")
        }
        try reopened.setAnswerFeedback(paperID: paper.id, answerID: answer.id, rating: nil, comment: "")
        guard try reopened.answerFeedback(paperID: paper.id).isEmpty,
              try reopened.chatSession(paperID: paper.id) == session else {
            throw PaperDeskError.invalid("撤销反馈时改变了阅读记录。")
        }
        print("PASS: local answer ratings update, stay separate from chat, survive backup and can be removed")
        print("PASS: per-paper goals, thread IDs and messages are persisted and backed up; article excerpts carry PDF pages")
    }

    static func checkExtractiveStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperdesk-extractive-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.pdf")
        try SamplePDF.create(at: source)
        let root = directory.appendingPathComponent("library")
        let store = try LibraryStore(rootURL: root)
        let paper = try store.importPDF(from: source, title: "Sample paper", pageCount: 3)
        let original = "Eq. (2) gives α.\nA\nfinite  value is sufficient."
        let candidates = ExtractiveSummary.candidates(pageIndex: 1, pageLabel: "ii", text: original)
        guard candidates.map(\.text) == ["Eq. (2) gives α.", "A\nfinite  value is sufficient."] else {
            throw PaperDeskError.invalid("原文切分修改了公式、空白或缩写。")
        }
        let response = String(decoding: try JSONEncoder().encode(candidates.map(\.id)), as: UTF8.self)
        let verified = try ExtractiveSummary.verifiedSources(response: response, from: candidates, maximum: 2)
        guard (try? ExtractiveSummary.verifiedSources(response: "[\"invented-source\"]", from: candidates, maximum: 2)) == nil,
              (try? ExtractiveSummary.verifiedSources(response: "Comment: " + response, from: candidates, maximum: 2)) == nil,
              (try? ExtractiveSummary.verifiedSources(response: response, from: candidates, maximum: 1)) == nil else {
            throw PaperDeskError.invalid("摘录接受了缺少来源的内容。")
        }
        let note = try store.recordExtractiveSummary(paperID: paper.id, documentHash: paper.fileHash, sources: verified)
        let second = try store.recordExtractiveSummary(paperID: paper.id, documentHash: paper.fileHash, sources: verified)
        let reopened = try LibraryStore(rootURL: root)
        let messages = try reopened.extractiveSummaryMessages(paperID: paper.id)
        let record = try reopened.extractiveSummary(noteID: note.id)
        let exported = try reopened.exportMarkdown(paperID: paper.id)
        guard second.id == note.id, record == candidates, messages.count == 1, messages[0].summarySources == candidates,
              messages[0].summaryNoteID == note.id, exported.contains("PDF 第 2 页\nA\nfinite  value is sufficient.") else {
            throw PaperDeskError.invalid("原文摘录未按页准确保存、重载或导出。")
        }
        guard (try? reopened.updateNote(id: note.id, content: "Rewritten", status: "accepted", expectedRevision: 1)) == nil else {
            throw PaperDeskError.invalid("已核对的原文摘录可以被改写。")
        }
        try reopened.deleteNote(id: note.id)
        guard try reopened.extractiveSummaryMessages(paperID: paper.id).isEmpty,
              try reopened.extractiveSummary(noteID: note.id).isEmpty else {
            throw PaperDeskError.invalid("删除笔记后仍保留原文摘录。")
        }
        print("PASS: original sentences and page references survive storage and export; invalid selections and rewrites are rejected")
    }

}
