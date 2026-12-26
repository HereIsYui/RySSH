import AppKit
import Combine

enum TerminalCommandOutcome {
    case unavailable(String)
    case completed(TerminalCommandEvidence)
}

/// One local exchange owns the terminal keyboard until it returns to SSH.
@MainActor
final class TerminalConversation {
    private weak var terminal: SessionTerminalView?
    private let host: Host
    private let endpoint: String
    private let directory: String?
    private let settings: AIModelSettings
    private let inspect: (ServerInspection) async throws -> String
    private let run: (Host, String) async throws -> RemoteCommandResult
    private let request = TerminalAIRequest()
    private let model: AIModelConfiguration?
    private let history: [TerminalHistoryTurn]
    private var explanationEvidence: TerminalCommandEvidence?
    private var observations = Set<AnyCancellable>()
    private var printedResult: UUID?
    private let canFill: Bool

    init(terminal: SessionTerminalView, host: Host, endpoint: String, directory: String?,
         settings: AIModelSettings, inspect: @escaping (ServerInspection) async throws -> String,
         run: @escaping (Host, String) async throws -> RemoteCommandResult) {
        self.terminal = terminal
        self.canFill = terminal.atPrompt && terminal.getTerminal().bracketedPasteMode
        self.host = host
        self.endpoint = endpoint
        self.directory = directory
        self.settings = settings
        self.model = settings.configuration
        self.history = terminal.conversationMemory.turns(for: settings.configuration)
        self.inspect = inspect
        self.run = run
    }

    func start(_ question: String) {
        request.question = question
        request.$phase.sink { [weak self] in self?.display($0) }.store(in: &observations)
        settings.$configuration.dropFirst().sink { [weak self] _ in
            self?.cancel("模型设置已更改，请重新提问。")
        }.store(in: &observations)
        if Self.asksAboutLastCommand(question) {
            switch recentOutcome() {
            case .completed(let evidence): explanationEvidence = evidence
            case .unavailable(let reason):
                line(reason)
                finish()
                return
            case nil:
                if question.rangeOfCharacter(from: CharacterSet(charactersIn: ":：`\n")) == nil {
                    line("这个标签里还没有可解读的命令结果。可以在 Bash 或 zsh 里运行一条命令后再问，或把报错贴在问题里。")
                    finish()
                    return
                }
            }
        }
        if explanationEvidence == nil, let kind = ServerInspection.match(question) {
            request.review(kind)
        } else if settings.configuration != nil {
            request.submit(using: settings, target: host, history: history, directory: directory, evidence: explanationEvidence)
        } else {
            line("请在「设置 → AI 模型设置」中选择模型，再回来提问。")
            finish()
        }
    }

    private static func asksAboutLastCommand(_ question: String) -> Bool {
        let text = question.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        if ["为什么报错", "怎么报错了", "为什么失败了", "哪里出错了", "刚才怎么了", "whydiditfail"].contains(text) { return true }
        let mentionsCommand = ["上个命令", "上条命令", "上一条命令", "上一个命令", "这条命令", "刚执行的命令", "刚才的输出",
                               "刚才的命令", "lastcommand", "previouscommand", "previouserror"].contains(where: text.contains)
        let refersBack = ["刚才", "刚刚", "上一条", "这个", "上个", "上一个"].contains(where: text.contains)
        let mentionsError = ["报错", "错误", "失败", "出错", "没成功", "没跑通"].contains(where: text.contains)
        let asksWhy = ["为什么", "为何", "怎么回事", "怎么了", "什么原因", "什么问题", "什么意思", "解释", "解读", "分析", "看看", "看下", "原因",
                       "哪里", "哪儿", "why", "explain"].contains(where: text.contains)
        return asksWhy && (mentionsCommand || (refersBack && mentionsError))
    }

    private func recentOutcome() -> TerminalCommandOutcome? {
        guard let terminal else { return nil }
        if let reviewed = terminal.lastReviewed, reviewed.generation == terminal.manualCommandGeneration {
            return reviewed.model == model ? reviewed.outcome : nil
        }
        return terminal.lastManualCommand.map(TerminalCommandOutcome.completed)
    }

    private func remember(_ answer: String, command: String? = nil, cwd: String? = nil, result: RemoteCommandResult? = nil) {
        guard let model, settings.configuration == model, let key = try? settings.apiKey() else { return }
        terminal?.conversationMemory.record(for: model, question: request.question, answer: answer,
                                            command: command, directory: cwd, result: result, apiKey: key)
    }

    private func line(_ text: String, _ tone: SessionTerminalView.LineTone? = nil) {
        terminal?.writeLocalLine(text, tone: tone)
    }

    private func display(_ phase: TerminalAIRequest.Phase) {
        switch phase {
        case .idle: return
        case .loading:
            if let evidence = explanationEvidence {
                line("正在解读上一条命令 · " + evidence.command + " · 退出码 " + String(evidence.exitCode))
            } else { line("AI 正在分析问题…") }
        case .cancelled: line("已取消。"); finish()
        case .failed(let error): line(error, .error); finish()
        case .answer(let reply):
            if let evidence = explanationEvidence {
                let result = RemoteCommandResult(stdout: evidence.output, stderr: "", exitCode: evidence.exitCode,
                                                 truncated: evidence.truncated)
                remember(reply.explanation, command: evidence.command, cwd: evidence.directory, result: result)
            } else { remember(reply.explanation, cwd: directory) }
            line("AI · " + reply.explanation, .answer)
            finish()
        case .inspection(.review(let kind, _)):
            line("查询「" + host.name + "」 · " + endpoint)
            line(kind.details)
            line("按 Y 查询，按 N 取消", .action)
        case .inspection(.running): line("正在查询…")
        case .inspection(.report(_, let result)):
            remember(result, cwd: directory)
            line("结果 · " + result, .answer)
            finish()
        case .inspection(.failure(_, let error)):
            remember(error, cwd: directory)
            line(error, .error)
            finish()
        case .execution(.review(let plan)):
            line("在「" + host.name + "」执行 · " + endpoint + " · 独立 SSH 连接")
            line("工作目录 · " + (directory ?? "登录初始目录"))
            line((plan.wasEdited ? "修改后的命令  " : "建议命令  ") + plan.command, .command)
            if !plan.explanation.isEmpty { line(plan.explanation) }
            line("问题、命令和输出将交给 " + plan.model.model + " 解读（" + plan.model.baseURL.absoluteString + "）。")
            line((plan.wasEdited ? "按 Y 确认执行" : "按 Y 执行") + "，按 E 编辑，按 N 取消，按 C 复制命令" + (canFill ? "，按 F 填入提示符" : ""), .action)
        case .execution(.editing(let plan)):
            line("编辑命令，按回车重新预览，按 Esc 取消。")
            terminal?.editCommand(plan.command, id: plan.id)
        case .execution(.running(let plan)):
            if let terminal {
                terminal.lastReviewed = (terminal.manualCommandGeneration, plan.model, .unavailable("上条命令尚未返回执行结果。"))
            }
            line("已确认，正在执行…")
        case .execution(.failed(let plan, let error)):
            terminal?.lastReviewed?.outcome = .unavailable(error)
            remember(error, command: plan.command, cwd: directory)
            line(error, .error)
            finish()
        case .execution(.captured(let capture, let interpretation)):
            if printedResult != capture.plan.id {
                printedResult = capture.plan.id
                let result = capture.result
                if let terminal, let key = try? settings.apiKey() {
                    let safe = result.forModel(apiKey: key, limit: 4096)
                    terminal.lastReviewed?.outcome = .completed(TerminalCommandEvidence(
                        command: RemoteCommandResult.modelText(capture.plan.command, apiKey: key),
                        directory: directory, exitCode: safe.exitCode,
                        output: [safe.stdout, safe.stderr].filter { !$0.isEmpty }.joined(separator: "\n"), truncated: safe.truncated))
                }
                if !result.stdout.isEmpty { line(result.stdout) }
                if !result.stderr.isEmpty { line("标准错误", .error); line(result.stderr) }
                line("退出码 " + String(result.exitCode) + (result.truncated ? " · 输出已截断" : ""))
            }
            switch interpretation {
            case .loading: line("正在解读…")
            case .ready(let text):
                remember(text, command: capture.plan.command, cwd: directory, result: capture.result)
                line("AI · " + text)
                finish()
            case .failed(let error): line(error, .error); line("按 R 仅重试解读，按 Esc 返回终端")
            }
        }
    }

    func handle(_ key: String) {
        guard let terminal, terminal.isSelected, terminal.process.running else { return }
        if key == "escape" { cancel(); return }
        switch (request.phase, key) {
        case (.inspection(.review(_, let ticket)), "y"):
            request.confirm(ticket, run: inspect)
        case (.execution(.review(let plan)), "y"):
            guard settings.configuration == plan.model else { cancel("模型设置已更改，请重新提问。"); return }
            request.execute(plan.id, host: host, model: plan.model, run: run, explain: explain)
        case (.execution(.review(let plan)), "e"):
            request.beginEditing(plan.id)
        case (.execution(.review), "c"):
            request.copy(to: .general)
            if let notice = request.copyNotice { line(notice) }
        case (.execution(.review(let plan)), "f") where canFill:
            finish()
            if !terminal.fill(plan.command) { NSSound.beep() }
        case (.inspection(.review), "n"), (.execution(.review), "n"):
            cancel()
        case (.execution(.captured(let capture, .failed)), "r"):
            request.retryExplanation(capture.plan.id, host: host, model: settings.configuration, explain: explain)
        default: break
        }
    }

    func reviewEdits(_ id: UUID, command: String) {
        guard let terminal, terminal.isSelected, terminal.process.running else { return }
        do { try request.submitEdit(id, command: command) }
        catch {
            line(error.localizedDescription)
            terminal.editCommand(command, id: id)
        }
    }

    private func explain(_ plan: TerminalAIRequest.CommandPlan, result: RemoteCommandResult) async throws -> String {
        guard settings.configuration == plan.model else { throw CancellationError() }
        return try await AICommandClient.explain(question: plan.question, command: plan.command, result: result,
                                                 settings: plan.model, apiKey: settings.apiKey(), history: history, directory: directory)
    }

    func cancel(_ reason: String = "已取消。") {
        observations.removeAll()
        if case .execution(.editing) = request.phase { terminal?.discardQuestion() }
        if case .execution(.running) = request.phase {
            line("已停止等待，请在主机上核对命令的执行结果。")
        } else if case .execution(.captured(let capture, _)) = request.phase {
            remember("已取得执行结果。", command: capture.plan.command, cwd: directory, result: capture.result)
            line("命令已执行，已返回终端。")
        } else { line(reason) }
        request.reset()
        finish()
    }

    private func finish() {
        observations.removeAll()
        terminal?.endConversation()
    }
}
