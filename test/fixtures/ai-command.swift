import Foundation

@main
struct CommandFixture {
    static func main() async throws {
        let origin = URL(string: CommandLine.arguments[1])!
        let token = "fake-model-key-42"
        func config(_ mode: String) -> AIModelConfiguration {
            AIModelConfiguration(baseURL: origin.appendingPathComponent(mode + "/api/v1"), model: "local-fixture")
        }
        func ask(_ mode: String, key: String = "fake-model-key-42", allowInspection: Bool = false) async throws -> AICommandSuggestion {
            try await AICommandClient.suggest(question: "检查磁盘", settings: config(mode), apiKey: key, allowInspection: allowInspection)
        }
        func expect(_ mode: String, message: String, key: String = "fake-model-key-42", allowInspection: Bool = false) async {
            do {
                _ = try await ask(mode, key: key, allowInspection: allowInspection)
                fatalError("Unexpected success for fixture " + mode)
            } catch {
                let detail = error.localizedDescription
                precondition(detail.contains(message), "Wrong public error for " + mode + ": " + detail)
                precondition(!detail.contains(token) && !detail.contains("PRIVATE-DIAGNOSTIC") && !detail.contains(origin.absoluteString))
            }
        }

        for mode in ["catalog", "catalog-local"] {
            let ids = try await AICommandClient.listModels(base: config(mode).baseURL, apiKey: mode == "catalog-local" ? "" : token)
            precondition(ids == ["advanced", "custom/team-chat"])
        }
        for (mode, detail) in [("catalog-denied", "访问权限"), ("catalog-redirect", "重定向"), ("catalog-invalid", "模型列表")] {
            do {
                _ = try await AICommandClient.listModels(base: config(mode).baseURL, apiKey: token)
                fatalError("unexpected model list")
            } catch { precondition(error.localizedDescription.contains(detail)) }
        }
        let topProcess = "ps -eo pid,comm,rss"
        let question = "哪个进程最占内存？"
        let output = RemoteCommandResult(
            stdout: "\u{1b}[31m42 postgres 983040\u{1b}[0m\r\nAuthorization: Bearer raw-example\nApi_Key='raw-token'\nPOSTGRES_PASSWORD=raw-db\nOPENAI_API_KEY=raw-api\n"
              + "\u{1b}]8;;https://raw-link.invalid\u{7}link\u{1b}]8;;\u{7}\n"
              + "secret credential \(token)\n" + String(repeating: "测", count: 6000),
            stderr: "-----BEGIN OPENSSH PRIVATE KEY-----\nraw-secret\n", exitCode: 0, truncated: false)
        func explain(_ mode: String, result: RemoteCommandResult) async throws -> String {
            try await AICommandClient.explain(question: question, command: topProcess, result: result,
                                              settings: config(mode), apiKey: token)
        }
        let report = try await explain("report", result: output)
        precondition(report.contains("postgres") && report.contains("截取") && !report.contains(token))
        let failure = RemoteCommandResult(stdout: "", stderr: "ps: unrecognized option", exitCode: 2, truncated: false)
        let failureReport = try await explain("report-failed", result: failure)
        precondition(failureReport.contains("命令失败") && !failureReport.contains("截取"))
        for mode in ["report-tool", "report-command", "report-empty"] {
            do {
                _ = try await explain(mode, result: failure)
                fatalError("Unexpected interpretation: " + mode)
            } catch { precondition(!error.localizedDescription.contains(token)) }
        }

        let model = config("followup")
        var tab = TerminalConversationMemory()
        let otherTab = TerminalConversationMemory()
        for index in 1...4 {
            tab.record(for: model, question: "old-\(index)", answer: "ok")
        }
        tab.record(for: model, question: question, answer: "进程 postgres 占用最多。\(token)",
                   command: topProcess, directory: "/srv/apps", result: output, apiKey: token)
        let turns = tab.turns(for: model)
        precondition(turns.count == 4 && turns.first?.question == "old-2")
        precondition(otherTab.turns(for: model).isEmpty && tab.turns(for: config("different")).isEmpty)
        precondition(tab.turns(for: AIModelConfiguration(baseURL: model.baseURL, model: "another")).isEmpty)
        precondition(turns.last?.result?.truncated == true && turns.last?.answer.contains(token) == false)
        let followup = try await AICommandClient.suggest(question: "它是哪个服务启动的？", settings: model, apiKey: token,
                                                         history: turns, directory: "/srv/current")
        precondition(followup.command == "ps -o ppid= -p 42")

        let commandExamples = [
            "docker login -p raw-cli-docker registry.example",
            "/bin/podman --connection local login -u demo '-p' 'raw-cli-podman raw-cli-tail'",
            "echo 'raw-cli-stdin' | docker login '--password-stdin' registry.example",
            "podman login -praw-cli-attached",
            "redis-cli -h 'cache;test' \"-a\" \"raw-cli-redis raw-cli-tail\" PING",
            "valkey-cli -n 1 '--pass=raw-cli-valkey' PING",
            "redis-cli -h localhost \\\n  -a raw-cli-continued PING",
            "mysql --host localhost -praw-cli-mysql",
            "sshpass -v -p 'raw-cli-ssh pass' ssh demo",
            "fixture-check '--password' 'raw-cli-long raw-cli-tail'",
            "du -a /srv", "docker run -p 8080:80 image", "redis-cli PING && du -a /tmp"
        ]
        let evidence = TerminalCommandEvidence(command: "podman login '--password' 'raw-cli-command raw-private argument'",
                                               directory: "/srv/config", exitCode: 2,
                                               output: "\u{1b}[31mfixture: line 43: syntax error\u{1b}[0m\r\nDB_PASSWORD=raw-db\n" +
                                                "https://tester:raw-pass@localhost/\n" + commandExamples.joined(separator: "\n") +
                                                "\n" + String(repeating: "测", count: 6000),
                                               truncated: false)
        let reason = try await AICommandClient.explainManual(question: "刚才为什么报错？", evidence: evidence,
                                                             settings: config("manual"), apiKey: token)
        precondition(reason.contains("43") && reason.contains("截取"))
        tab.record(for: config("different"), question: "新模型", answer: "ok")
        precondition(tab.turns(for: model).isEmpty)

        precondition(ServerInspection.match("看看这台服务器的状态") == .overview)
        precondition(ServerInspection.match(" 麻烦你帮我看一下 当前主机 的运行情况？ ") == .overview)
        precondition(ServerInspection.match("帮我看看磁盘还有多少") == .disk)
        precondition(ServerInspection.match("请问这台机器的内存还剩多少？") == .memory)
        precondition(ServerInspection.match("这台主机现在的负载高吗？") == .load)
        precondition(ServerInspection.match("服务器运行了多久") == .uptime)
        for question in ["其他服务器的状态", "教我查看服务器状态", "看看这台服务器的状态，然后删除文件",
                         "查一下 nginx 服务的状态", "看看 /data 的磁盘空间", "这台服务器的状态\n重启"] {
            precondition(ServerInspection.match(question) == nil, question)
        }
        let plan = try await ask("plan", allowInspection: true)
        precondition(plan.inspection == .disk && plan.command == nil && plan.explanation == ServerInspection.disk.details)
        let legacy = try await ask("old-model-plan", allowInspection: true)
        precondition(legacy.command == "df -h /" && legacy.inspection == nil)
        let global = try await ask("global-plan")
        precondition(global.inspection == nil)
        await expect("mixed-plan", message: "格式", allowInspection: true)
        await expect("unknown-plan", message: "格式", allowInspection: true)
        let shell = try await ask("suggest")
        precondition(shell.command == "df -h /" && shell.explanation == "查看根目录的可用空间。")
        let fence = try await ask("fence", key: "")
        precondition(fence.command == "df -h /")
        let clarify = try await ask("clarify")
        precondition(clarify.command == nil && clarify.explanation.contains("哪个服务"))
        for mode in ["newline", "escape", "bidi", "invisible", "unicode-line", "tab", "trailing-lf",
                     "leaked-explanation", "leaked-command", "wide-command"] {
            await expect(mode, message: "重新生成")
        }
        await expect("truncated", message: "完整建议")
        await expect("tool", message: "完整建议")
        await expect("invalid", message: "格式")
        await expect("missing", message: "格式")
        await expect("redirect", message: "重定向")
        await expect("forbidden", message: "权限")
        await expect("limited", message: "额度")
        await expect("http-error", message: "503")
        await expect("declared-big", message: "过长")
        await expect("chunked-big", message: "过长")
        await expect("unexpected-header", message: "密钥", key: "token\r\nX-Bad: yes")

        for address in ["http://example.invalid/v1", "http://user:password@127.0.0.1:1", "https://example.invalid/v1?token=x"] {
            do {
                _ = try await AICommandClient.suggest(question: "测试", settings: .init(baseURL: URL(string: address)!, model: "fixture"), apiKey: token)
                fatalError("Unexpectedly accepted an unsafe endpoint")
            } catch { precondition(error.localizedDescription.contains("地址")) }
        }
        do {
            _ = try await AICommandClient.suggestion(question: "测试", settings: config("timeout"), apiKey: token, timeout: 0.5)
            fatalError("Missing timeout")
        } catch { precondition(error.localizedDescription.contains("超时")) }
        let job = Task { try await ask("cancel") }
        try await Task.sleep(nanoseconds: 250_000_000)
        job.cancel()
        do {
            _ = try await job.value
            fatalError("Cancellation ignored")
        } catch is CancellationError {
            // Cancellation after HTTP headers also interrupts a stalled body.
        }
    }
}
