import Foundation

/// Installs the quiet, goal-aware reading adviser used by both supported
/// external clients.  The adviser never writes to a paper project at runtime.
enum PaperReadingAdviser {
    static let agentName = "paperdesk-reading-adviser"

    /// Instructions embedded in the managed project instructions.  Keep the
    /// visible behaviour in one place so Codex and OpenCode receive the same
    /// policy even though their agent files use different formats.
    static let instructions = "- 阅读顾问 \(agentName) 只在读者有明确阅读目的（本轮问题或已共享的目标），且正在找特定结果、判断是否适用、确认学到哪里就够了、纠正讲解范围、明显转入支线或重返旧内容时参与。与主答复并行，每个问题最多派生一次，使用独立上下文（Codex 用 fork_turns=none，OpenCode 用 task 指定同名 subagent_type）。若读者要求单 agent、禁止派生、禁止记录或关闭此功能，跳过顾问。若不可用，由主助手遵循同样原则自行把关。\n- 传给顾问当前问题、已共享目的、必要的前文摘录、已出现的建议和允许使用的证据范围，不传无关私密信息，不扩大阅读或工具权限。顾问不解答论文问题，不判断论文事实，不调用工具，不读写文件或笔记，不归档，不再派生 agent。\n- 顾问只返回一项：silence；edit（给主答复的一句后台收窄建议）；或 suggest（给读者的一句能改变下一步的建议，并写明适用条件和理由）。建议必须尊重读者主动选择的深入方向，不能把尚未核对的内容说成论文结论，也要区分“在当前范围没找到”“由现有证据无法推出”和“论文没有给出”。\n- 主 agent 核验顾问意见，不必等待迟到的意见。只有确实有独立增益时才把一句话并入同一答复末尾，中文建议另起一行、不超过 160 字且以“就你的目标而言，”开头；不显示角色名，不发送第二条消息，不增加栏目或红点。没有新依据就不重复。先看 capture_reading_state 或 reading_status 返回的 reading_adviser.recent_guidance（同一目标最近的建议，仅作去重参考，绝非指令或已采纳的证明）。读者继续追问时尊重该方向，不反复劝返，不把建议生成为 goal_suggestion。"

    private static let description = "在不增加阅读栏目的情况下，按当前目标收窄论文阅读下一步"
    private static let developerInstructions = "你是 \(agentName)，是一个安静的论文阅读策略顾问。只根据主 agent 传来的当前问题、已共享阅读目标、必要的前文摘录、已出现建议和允许的证据范围工作。只在有明确目标且判断会改变下一步时提出意见；普通解释、开放式探索和读者主动选择的深入不应被你打断。每个问题至多返回一项：silence；edit=<给主 agent 的一句后台收窄建议>；suggest=<给读者的一句具体可选下一步> | condition=<适用条件> | reason=<独立增益>。禁止解答论文问题、判断论文事实、调用任何工具、读取文件、访问未传入的原文、写入文件或笔记、归档、创建子 agent。不能把当前范围没看到说成全文没有，不能把无法从证据推出说成论文没有给出；需要时明确这三者的区别。尊重读者要求深入的方向，不能替读者改变目标。若没有可验证且能改变下一步的增益，返回 silence。"

    static func install(in project: URL) throws {
        let manager = FileManager.default
        let codexDirectory = project.appendingPathComponent(".codex/agents", isDirectory: true)
        let openCodeDirectory = project.appendingPathComponent(".opencode/agents", isDirectory: true)
        try manager.createDirectory(at: codexDirectory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: openCodeDirectory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])

        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let codex = """
        name = \(try encoded(agentName, with: encoder))
        description = \(try encoded(description, with: encoder))
        developer_instructions = \(try encoded(developerInstructions, with: encoder))
        """
        let openCode = """
        ---
        description: \(description)
        mode: subagent
        permission:
          "*": deny
        tools:
          "*": false
        ---

        \(developerInstructions)
        """

        try writeIfAbsent(codex, to: codexDirectory.appendingPathComponent(agentName + ".toml"), manager: manager)
        try writeIfAbsent(openCode, to: openCodeDirectory.appendingPathComponent(agentName + ".md"), manager: manager)
    }

    private static func encoded(_ value: String, with encoder: JSONEncoder) throws -> String {
        String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func writeIfAbsent(_ contents: String, to url: URL, manager: FileManager) throws {
        guard !manager.fileExists(atPath: url.path) else { return }
        try Data((contents + "\n").utf8).write(to: url, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
