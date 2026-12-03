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

        request.reset(to: .execution(.review(plan)))
        request.beginEditing(plan.id)
        request.execute(plan.id, host: host, model: model, run: run, explain: explain)
        for invalid in [" ", "ls\npwd", "ls\u{202e}", String(repeating: "a", count: 4097)] {
            do { try request.submitEdit(plan.id, command: invalid); fatalError("Invalid edit accepted") }
            catch {}
        }
        guard case .execution(.editing) = request.phase else { fatalError("Ran an unfinished edit") }
        let editedCommand = "ps -o pid,comm,rss | head -20"
        try! request.submitEdit(plan.id, command: editedCommand)
        guard case .execution(.review(let edited)) = request.phase,
              edited.wasEdited, edited.id != plan.id, edited.command == editedCommand,
              edited.host == host, edited.model == model else { fatalError("Missing revised review ticket") }
        let revisedRun: @MainActor (Host, String) async throws -> RemoteCommandResult = { target, command in
            precondition(target == host && command == editedCommand)
            runs += 1
            return result
        }
        let revisedExplain: TerminalAIRequest.Explain = { pinned, _ in
            precondition(pinned.command == editedCommand && pinned.id == edited.id)
            return "已执行修改后的命令"
        }
        request.execute(plan.id, host: host, model: model, run: revisedRun, explain: revisedExplain)
        request.execute(edited.id, host: host, model: changed, run: revisedRun, explain: revisedExplain)
        guard case .execution(.review) = request.phase, runs == 1 else { fatalError("Stale approval ran") }
        request.execute(edited.id, host: host, model: model, run: revisedRun, explain: revisedExplain)
        request.execute(edited.id, host: host, model: model, run: revisedRun, explain: revisedExplain)
        while request.sending { await Task.yield() }
        precondition(runs == 2)
        request.reset(to: .execution(.review(plan)))
        request.beginEditing(plan.id)
        request.leaveSession()
        try! request.submitEdit(plan.id, command: editedCommand)
        guard case .idle = request.phase else { fatalError("Accepted an edit after leaving the session") }
    }
}
