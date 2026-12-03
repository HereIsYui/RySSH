import AppKit
import Combine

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
        self.inspect = inspect
        self.run = run
    }

    func start(_ question: String) {
        request.question = question
        request.$phase.sink { [weak self] in self?.display($0) }.store(in: &observations)
        settings.$configuration.dropFirst().sink { [weak self] _ in
            self?.cancel("模型设置已更改，请重新提问。")
        }.store(in: &observations)
        if let kind = ServerInspection.match(question) {
            request.review(kind)
        } else if settings.configuration != nil {
            request.submit(using: settings, target: host)
        } else {
            line("请在侧栏「AI 模型设置」中选择模型，再回来提问。")
            finish()
        }
    }

    private func line(_ text: String) { terminal?.writeLocalLine(text) }

    private func display(_ phase: TerminalAIRequest.Phase) {
        switch phase {
        case .idle: return
        case .loading: line("AI 正在生成命令…")
        case .cancelled: line("已取消。"); finish()
        case .failed(let error): line(error); finish()
        case .answer(let reply): line("AI · " + reply.explanation); finish()
        case .inspection(.review(let kind, _)):
            line("查询「" + host.name + "」 · " + endpoint)
            line(kind.details)
            line("按 Y 查询，按 N 取消")
        case .inspection(.running): line("正在查询…")
        case .inspection(.report(_, let result)): line("结果 · " + result); finish()
        case .inspection(.failure(_, let error)): line(error); finish()
        case .execution(.review(let plan)):
            line("在「" + host.name + "」执行 · " + endpoint + " · 独立 SSH 连接")
            line("工作目录 · " + (directory ?? "登录初始目录"))
            line("建议命令  " + plan.command)
            line(plan.explanation)
            line("问题、命令和输出将交给 " + plan.model.model + " 解读（" + plan.model.baseURL.absoluteString + "）。")
            line("按 Y 执行，按 N 取消，按 C 复制命令" + (canFill ? "，按 F 填入提示符" : ""))
        case .execution(.running): line("已确认，正在执行…")
        case .execution(.failed(_, let error)): line(error); finish()
        case .execution(.captured(let capture, let interpretation)):
            if printedResult != capture.plan.id {
                printedResult = capture.plan.id
                let result = capture.result
                if !result.stdout.isEmpty { line(result.stdout) }
                if !result.stderr.isEmpty { line("标准错误"); line(result.stderr) }
                line("退出码 " + String(result.exitCode) + (result.truncated ? " · 输出已截断" : ""))
            }
            switch interpretation {
            case .loading: line("正在解读…")
            case .ready(let text): line("AI · " + text); finish()
            case .failed(let error): line(error); line("按 R 仅重试解读，按 Esc 返回终端")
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

    private func explain(_ plan: TerminalAIRequest.CommandPlan, result: RemoteCommandResult) async throws -> String {
        guard settings.configuration == plan.model else { throw CancellationError() }
        return try await AICommandClient.explain(question: plan.question, command: plan.command, result: result,
                                                 settings: plan.model, apiKey: settings.apiKey())
    }

    func cancel(_ reason: String = "已取消。") {
        observations.removeAll()
        if case .execution(.running) = request.phase {
            line("已停止等待，请在主机上核对命令的执行结果。")
        } else if case .execution(.captured(_, .loading)) = request.phase {
            line("命令已执行，中文解读已停止。")
        } else { line(reason) }
        request.reset()
        finish()
    }

    private func finish() {
        observations.removeAll()
        terminal?.endConversation()
    }
}
