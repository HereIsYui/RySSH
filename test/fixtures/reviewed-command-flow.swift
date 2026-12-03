import Foundation

@main
struct ReviewedCommandFixture {
    @MainActor static func main() async {
        let host = Host(name: "fixture", alias: "demo", hostname: nil, username: nil, identityFile: nil,
                        configFile: nil, port: nil, auth: "key", services: [])
        let model = AIModelConfiguration(baseURL: URL(string: "http://127.0.0.1:9123")!, model: "fixture")
        let changed = AIModelConfiguration(baseURL: model.baseURL, model: "other")
        let request = TerminalAIRequest()
        let plan = TerminalAIRequest.CommandPlan(question: "哪个进程占内存", command: "ps -o comm,rss", explanation: "查看内存",
                                                host: host, model: model)
        let result = RemoteCommandResult(stdout: "worker 420", stderr: "partial", exitCode: 2, truncated: true)
        var runs = 0, interpretations = 0
        let run: @MainActor (Host, String) async throws -> RemoteCommandResult = { target, command in
            precondition(target == host && command == plan.command)
            runs += 1
            return result
        }
        let explain: TerminalAIRequest.Explain = { pinned, captured in
            precondition(pinned.id == plan.id && pinned.model == model && pinned.question == plan.question)
            precondition(captured.stdout == result.stdout && captured.exitCode == 2 && captured.truncated)
            interpretations += 1
            if interpretations == 1 { throw CocoaError(.fileReadUnknown) }
            return "进程 worker 使用了 420 KiB。"
        }

        request.reset(to: .execution(.review(plan)))
        request.execute(UUID(), host: host, model: model, run: run, explain: explain)
        request.execute(plan.id, host: host, model: changed, run: run, explain: explain)
        guard case .execution(.review) = request.phase else { fatalError("wrong confirmation accepted") }
        request.leaveSession()
        request.execute(plan.id, host: host, model: model, run: run, explain: explain)
        precondition(runs == 0 && interpretations == 0)

        request.reset(to: .execution(.review(plan)))
        request.execute(plan.id, host: host, model: model, run: run, explain: explain)
        request.execute(plan.id, host: host, model: model, run: run, explain: explain)
        while request.sending { await Task.yield() }
        guard case .execution(.captured(_, .failed)) = request.phase else { fatalError("lost failed interpretation") }
        request.retryExplanation(plan.id, host: host, model: changed, explain: explain)
        guard case .execution(.captured(_, .failed)) = request.phase else { fatalError("model changed") }
        request.retryExplanation(plan.id, host: host, model: model, explain: explain)
        request.retryExplanation(plan.id, host: host, model: model, explain: explain)
        while request.sending { await Task.yield() }
        guard case .execution(.captured(_, .ready(let s))) = request.phase, s.contains("worker") else { fatalError("no report") }
        precondition(runs == 1 && interpretations == 2)

        var continuation: CheckedContinuation<RemoteCommandResult, Never>?
        var finished = false
        request.reset(to: .execution(.review(plan)))
        request.execute(plan.id, host: host, model: model, run: { _, _ in
            let value = await withCheckedContinuation { continuation = $0 }
            finished = true
            return value
        }, explain: explain)
        while continuation == nil { await Task.yield() }
        request.leaveSession()
        continuation?.resume(returning: result)
        while !finished { await Task.yield() }
        guard case .execution(.failed) = request.phase else { fatalError("late result accepted") }
        precondition(interpretations == 2)
    }
}
