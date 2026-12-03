import AppKit
import Combine

@MainActor
final class TerminalAIRequest: ObservableObject {
    struct CommandPlan {
        let id = UUID()
        let question: String
        let command: String
        let explanation: String
        let host: Host
        let model: AIModelConfiguration
        var wasEdited = false
    }

    struct Captured {
        let plan: CommandPlan
        let result: RemoteCommandResult
    }

    enum Interpretation {
        case loading, ready(String), failed(String)
    }

    enum Execution {
        case review(CommandPlan)
        case editing(CommandPlan)
        case running(CommandPlan)
        case failed(CommandPlan, String)
        case captured(Captured, Interpretation)
    }

    typealias Explain = @MainActor (CommandPlan, RemoteCommandResult) async throws -> String

    enum Inspection {
        case review(ServerInspection, UUID)
        case running(ServerInspection)
        case report(ServerInspection, String)
        case failure(ServerInspection, String)
    }

    enum Phase {
        case idle, loading, cancelled
        case failed(String)
        case answer(AICommandSuggestion)
        case inspection(Inspection)
        case execution(Execution)
    }

    @Published var question = "" {
        didSet { if question != oldValue { reset() } }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var copyNotice: String?
    private var current: UUID?
    private var pending: Task<Void, Never>?

    var sending: Bool {
        switch phase {
        case .loading, .inspection(.running), .execution(.running), .execution(.captured(_, .loading)): return true
        default: return false
        }
    }

    func reset(to phase: Phase = .idle) {
        current = nil
        pending?.cancel()
        pending = nil
        copyNotice = nil
        self.phase = phase
    }

    func submit(using settings: AIModelSettings, target: Host? = nil, history: [TerminalHistoryTurn] = [],
                directory: String? = nil, evidence: TerminalCommandEvidence? = nil) {
        let prompt = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !prompt.isEmpty else { return }
        guard let configuration = settings.configuration else { return }
        reset(to: .loading)
        let id = UUID()
        current = id
        let key: String
        do {
            // Read the credential and its destination on the same MainActor turn.
            key = try settings.apiKey()
        } catch {
            finish(.failed(error.localizedDescription), id: id)
            return
        }
        pending = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                if let evidence {
                    let text = try await AICommandClient.explainManual(question: prompt, evidence: evidence,
                                                                        history: history, settings: configuration, apiKey: key)
                    self?.finish(.answer(AICommandSuggestion(explanation: text, command: nil, inspection: nil)), id: id)
                    return
                }
                let reply = try await AICommandClient.suggest(question: prompt, settings: configuration,
                                                              apiKey: key, allowInspection: target != nil,
                                                              history: history, directory: directory)
                guard !Task.isCancelled else { return }
                if target != nil, let kind = reply.inspection {
                    self?.finish(.inspection(.review(kind, UUID())), id: id)
                } else if let target, let command = reply.command {
                    let plan = CommandPlan(question: prompt, command: command, explanation: reply.explanation,
                                           host: target, model: configuration)
                    self?.finish(.execution(.review(plan)), id: id)
                } else {
                    self?.finish(.answer(reply), id: id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(.failed(error.localizedDescription), id: id)
            }
        }
    }

    func beginEditing(_ id: UUID) {
        guard case .execution(.review(let plan)) = phase, plan.id == id else { return }
        reset(to: .execution(.editing(plan)))
    }

    func submitEdit(_ id: UUID, command: String) throws {
        guard case .execution(.editing(let plan)) = phase, plan.id == id else { return }
        try ReviewedCommandRunner.validate(command)
        // The explanation described the original command. The new ticket covers only
        // the exact line the user has just edited and still needs a separate Y.
        let revised = CommandPlan(question: plan.question, command: command, explanation: "",
                                  host: plan.host, model: plan.model, wasEdited: true)
        reset(to: .execution(.review(revised)))
    }

    func execute(_ id: UUID, host: Host, model: AIModelConfiguration?,
                 run: @escaping @MainActor (Host, String) async throws -> RemoteCommandResult,
                 explain: @escaping Explain) {
        guard case .execution(.review(let plan)) = phase, plan.id == id,
              host == plan.host, model == plan.model else { return }
        reset(to: .execution(.running(plan)))
        current = id
        pending = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let result = try await run(plan.host, plan.command)
                guard let self, self.current == id, !Task.isCancelled else { return }
                self.interpret(Captured(plan: plan, result: result), using: explain)
            } catch {
                self?.finish(.execution(.failed(plan, error.localizedDescription)), id: id)
            }
        }
    }

    func retryExplanation(_ id: UUID, host: Host, model: AIModelConfiguration?, explain: @escaping Explain) {
        guard case .execution(.captured(let captured, .failed)) = phase, captured.plan.id == id,
              captured.plan.host == host, captured.plan.model == model else { return }
        interpret(captured, using: explain)
    }

    private func interpret(_ captured: Captured, using explain: @escaping Explain) {
        let id = UUID()
        current = id
        phase = .execution(.captured(captured, .loading))
        pending = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result: Interpretation
            do { result = .ready(try await explain(captured.plan, captured.result)) }
            catch { result = .failed(error.localizedDescription) }
            self?.finish(.execution(.captured(captured, result)), id: id)
        }
    }

    func review(_ kind: ServerInspection) {
        reset(to: .inspection(.review(kind, UUID())))
    }

    func confirm(_ ticket: UUID, run: @escaping @MainActor (ServerInspection) async throws -> String) {
        guard case .inspection(.review(let kind, let displayed)) = phase, ticket == displayed else { return }
        reset(to: .inspection(.running(kind)))
        current = ticket
        pending = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let summary = try await run(kind)
                self?.finish(.inspection(.report(kind, summary)), id: ticket)
            } catch {
                self?.finish(.inspection(.failure(kind, error.localizedDescription)), id: ticket)
            }
        }
    }

    func leaveSession() {
        // A model request in flight may return a new inspection proposal.
        switch phase {
        case .execution(.running(let plan)):
            reset(to: .execution(.failed(plan, "会话已切换或断开，执行结果未知。")))
        case .execution(.captured(let captured, .loading)):
            reset(to: .execution(.captured(captured, .failed("会话已切换或断开，解读已中止。"))))
        case .loading, .inspection(.running), .inspection(.review), .execution(.review), .execution(.editing): reset()
        default: break
        }
    }

    private func finish(_ result: Phase, id: UUID) {
        guard current == id else { return }
        current = nil
        pending = nil
        phase = result
    }

    func copy(to board: NSPasteboard) {
        let command: String
        switch phase {
        case .execution(.review(let plan)): command = plan.command
        case .answer(let reply):
            guard let text = reply.command else { return }
            command = text
        default: return
        }
        board.clearContents()
        copyNotice = board.setString(command, forType: .string)
            ? "已复制。请在目标终端中核对、粘贴并按回车。"
            : "写入剪贴板失败，请重试。"
    }
}
