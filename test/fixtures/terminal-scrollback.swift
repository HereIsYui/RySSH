import AppKit
import SwiftTerm

@main
@MainActor
struct ScrollbackFixture {
    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = SessionTerminalView(frame: window.contentView!.bounds)
        window.contentView = view
        window.makeFirstResponder(view)
        view.observePrompt()
        let progress = SSHConnectionProgress()
        view.onConnectionEvent = { progress.receive($0) }
        func event(_ name: String) {
            view.feed(text: "\u{1b}]782;ryssh-\(view.connectionToken):\(name)\u{7}")
        }
        event("ready")
        progress.end("会话已断开")
        event("server_unresponsive")
        precondition(progress.ended?.contains("保活") == true && progress.phase == .ready)
        progress.reset()
        precondition(progress.ended == nil && progress.failure == nil && progress.phase == .connecting)
        progress.end("进程先退出")
        event("ready")
        event("server_unresponsive")
        precondition(progress.phase == .ready && progress.ended?.contains("保活") == true)
        progress.reset()
        event("target_changed")
        progress.end("会话已断开")
        event("ready")
        precondition(progress.ended?.contains("连接资料") == true && progress.phase == .connecting)
        view.onConnectionEvent = nil
        view.feed(text: "\u{1b}[38;5;27m")
        let originalColor = view.getTerminal().currentAttribute.fg
        view.writeLocalLine("AI · 成功\u{1b}[2J", tone: .answer)
        precondition(view.getTerminal().currentAttribute.fg == originalColor)
        precondition(view.getTerminal().getLine(row: 0)?[0].attribute.fg == .ansi256(code: 13))
        view.feed(text: "\u{1b}[0m\u{1b}[H\u{1b}[2J")
        let home = CommandLine.arguments[2], shell = CommandLine.arguments[3]
        func start(_ terminal: SessionTerminalView) throws {
            let startup = Process(), output = Pipe()
            startup.executableURL = URL(fileURLWithPath: CommandLine.arguments[4])
            startup.arguments = ["--input-type=module", "-e",
                "import {querySessionCommand} from './src/terminal-session.js'; process.stdout.write(querySessionCommand(process.argv[1]))", terminal.promptToken]
            startup.standardOutput = output
            try startup.run()
            let command = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            startup.waitUntilExit()
            precondition(startup.terminationStatus == 0)
            let env = ["TERM=xterm-256color", "PATH=/usr/bin:/bin", "HOME=" + home, "SHELL=/bin/" + shell, "LANG=en_US.UTF-8"]
            terminal.startProcess(executable: "/bin/sh", args: ["-c", command], environment: env)
        }
        try start(view)
        defer { view.terminate() }
        func transcript() -> String {
            String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).replacingOccurrences(of: "\u{0}", with: "")
        }
        func until(file: StaticString = #file, line: UInt = #line, _ predicate: () -> Bool) async throws {
            for _ in 0..<250 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            fatalError("Unexpected terminal record: " + transcript(), file: file, line: line)
        }
        let suite = "local.ryssh.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AIModelSettings(defaults: defaults, vault: AIKeyVault(directory:
            URL(fileURLWithPath: home).appendingPathComponent("credentials")))
        try settings.save(baseURL: CommandLine.arguments[1], model: "fixture", newKey: "")
        let host = Host(name: "fixture", alias: "test", hostname: nil, username: nil, identityFile: nil,
                        configFile: nil, port: nil, auth: "key", services: [])
        var executions = 0, questions = [String]()
        var expectedCommand = "du -sh ."
        view.onQuestion = { text, directory in
            questions.append(text)
            precondition(directory == home + "/work-phone-backups", "Incorrect cwd: " + (directory ?? "nil"))
            let exchange = TerminalConversation(terminal: view, host: host, endpoint: "test", directory: directory,
                settings: settings, inspect: { _ in fatalError("Unexpected inspection") },
                run: { _, command in
                    precondition(command == expectedCommand)
                    executions += 1
                    return RemoteCommandResult(stdout: "\u{1b}[2J408M  .\n", stderr: "", exitCode: 0, truncated: false)
                })
            view.beginConversation(exchange, question: text)
        }
        let question = "查一下这个目录的磁盘占用"
        let insertion = NSRange(location: NSNotFound, length: 0)
        func enter() { view.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        func type(_ text: String) { view.insertText(text, replacementRange: insertion) }
        func draftLine() -> String {
            let term = view.getTerminal()
            let row = term.getCursorLocation().y
            return term.getLine(row: row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true,
                                                               characterProvider: term.getCharacter(for:)) ?? ""
        }
        func press(_ key: String) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: key,
                                         charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
            NSApplication.shared.sendEvent(event)
        }
        try await until { view.atPrompt }
        view.send(source: view, data: Array("sleep 0.12; cd \"$HOME/work-phone-backups\"\r".utf8)[...])
        view.insertText(question, replacementRange: NSRange(location: NSNotFound, length: 0))
        view.send(source: view, data: [13])
        try await until { transcript().contains("按 Y 执行") }
        view.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
        precondition(executions == 0)
        press("e")
        precondition(draftLine().contains("du -sh ."))
        type("y")
        type("\npwd")
        precondition(draftLine().contains("du -sh .y") && !draftLine().contains("pwd") && executions == 0)
        enter()
        try await until { transcript().contains("修改后的命令  du -sh .y") }
        precondition(executions == 0)
        press("e")
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await until { view.conversation == nil && view.atPrompt }
        precondition(transcript().contains("已取消") && executions == 0)
        let promptBeforeDraft = transcript()
        // Exercise the paste dispatch directly without touching the system clipboard.
        precondition(view.routeChinese("尚未提交\r\n另一行\n", pasted: true))
        precondition(draftLine().split(whereSeparator: \.isWhitespace).suffix(3) == ["qa$", "尚未提交", "另一行"]
                     && questions.count == 1, "Unexpected pasted draft: " + draftLine())
        type(String(repeating: "较长的中文", count: 30) + "行尾")
        precondition(transcript().contains("行尾") && window.firstResponder === view)
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        precondition(transcript() == promptBeforeDraft && window.firstResponder === view)
        type("查😀行")
        view.setMarkedText("yi", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: 1, length: 2))
        type("一")
        precondition(draftLine().contains("qa$ 查一行"), "Incorrect IME replacement: " + draftLine())
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        // Input methods deliver marked text and several committed fragments.
        // Every fragment stays at the shell prompt, even while the IME is active.
        let cursor = view.getTerminal().getCursorLocation()
        let marked = NSRange(location: 3, length: 0)
        view.setMarkedText("cha", selectedRange: marked, replacementRange: insertion)
        precondition(view.hasMarkedText() && view.conversation == nil && draftLine().contains("qa$ cha"))
        type("查一下")
        precondition(!view.hasMarkedText() && window.firstResponder === view)
        precondition(!view.subviews.contains { $0 is NSTextField })
        precondition(view.getTerminal().getCursorLocation().y == cursor.y)
        precondition(draftLine().contains("qa$ 查一下"), "Misaligned draft: " + draftLine())
        type("这个目陆")
        view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        type("录的磁盘占用")
        enter()
        try await until { transcript().components(separatedBy: "按 Y 执行").count == 3 }
        press("e")
        view.send(source: view, data: [21])
        type("du -sh -- ")
        view.setMarkedText("dang", selectedRange: NSRange(location: 4, length: 0), replacementRange: insertion)
        type("当前目录")
        expectedCommand = "du -sh -- 当前目录"
        enter()
        try await until { transcript().contains("修改后的命令  " + expectedCommand) }
        precondition(executions == 0)
        press("y")
        press("y")
        try await until { view.conversation == nil && view.atPrompt }
        precondition(executions == 1)
        expectedCommand = "du -sh ."
        let tail = transcript().components(separatedBy: "当前目录占用约 408M。").last!
        precondition(tail.contains("fixture-host") && tail.contains("qa$ "), "Missing multiline prompt: " + tail)
        view.send(source: view, data: Array("printf 'shell-%s\\n' resumed\r".utf8)[...])
        try await until { transcript().contains("shell-resumed") }
        try await until { view.atPrompt }
        // A foreground program can still receive a literal answer via Option-Return.
        view.send(source: view, data: Array("IFS= read -r -s reply; printf 'literal-%s\\n' \"$reply\"\r".utf8)[...])
        type("测试用隐藏文本")
        precondition(!transcript().contains("测试用隐藏文本"))
        let literalReturn = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, characters: "\r",
                                              charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        NSApplication.shared.sendEvent(literalReturn)
        try await until { transcript().contains("literal-测试用隐藏文本") && view.atPrompt }
        precondition(view.conversation == nil)
        // Fullscreen programs own their alternate screen and ordinary Return.
        let screen = "printf '\\033[?1049h'; IFS= read -r reply; printf '\\033[?1049lalt-%s\\n' \"$reply\"\r"
        view.send(source: view, data: Array(screen.utf8)[...])
        try await until { view.getTerminal().isCurrentBufferAlternate }
        type("你好")
        enter()
        try await until { transcript().contains("alt-你好") && view.atPrompt }
        // Chinese arguments to a normal shell command are still literal input.
        type("printf 'argument-%s\\n' ")
        type("中文文件名")
        enter()
        try await until { transcript().contains("argument-中文文件名") && view.atPrompt }
        // Erasing an entire shell command and typing leading spaces as separate
        // events must leave the empty editor available for a Chinese question.
        for eraseWithCtrlU in [true, false] {
            let count = questions.count
            type("ls")
            if eraseWithCtrlU {
                view.send(source: view, data: [21])
            } else {
                view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
                view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
            }
            type(" ")
            type(question)
            enter()
            try await until { transcript().components(separatedBy: "按 Y 执行").count == count + 2 }
            press("n")
            try await until { view.conversation == nil && view.atPrompt }
        }
        // A slow command on either shell outlasts the former 450ms type-ahead
        // timer. The single Return must produce exactly one review at the next prompt.
        view.send(source: view, data: Array("sleep 1\r".utf8)[...])
        type(question)
        enter()
        try await until { transcript().components(separatedBy: "按 Y 执行").count == 6 }
        press("n")
        try await until { view.conversation == nil && view.atPrompt }
        let record = transcript()
        precondition(!record.contains("command not found"))
        precondition(questions == Array(repeating: question, count: 5))
        for line in [question, "du -sh .", "408M  .", "退出码 0", "当前目录占用约 408M。", "shell-resumed"] {
            precondition(record.contains(line), "Missing transcript text: " + line)
        }

        type("ls ryssh-missing-fixture")
        enter()
        try await until { view.atPrompt && view.lastManualCommand?.command == "ls ryssh-missing-fixture" }
        type("刚才为什么报错")
        enter()
        try await until { view.conversation == nil && transcript().contains("上条命令找不到指定文件。") }
        precondition(executions == 1)

        // Open a second SSH tab to the same host and model. The same follow-up
        // should be answerable only in the tab that saw the missing file.
        view.isSelected = false
        let otherWindow = NSWindow(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: false)
        let other = SessionTerminalView(frame: otherWindow.contentView!.bounds)
        otherWindow.contentView = other
        otherWindow.makeFirstResponder(other)
        other.observePrompt()
        try start(other)
        defer { other.terminate() }
        other.onQuestion = { [weak other] text, directory in
            guard let other else { return }
            let exchange = TerminalConversation(terminal: other, host: host, endpoint: "test", directory: directory,
                settings: settings, inspect: { _ in fatalError("Unrequested query in second tab") },
                run: { _, _ in fatalError("Unrequested execution in second tab") })
            other.beginConversation(exchange, question: text)
        }
        try await until { other.atPrompt }
        other.insertText("刚才为什么报错", replacementRange: insertion)
        other.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let otherRecord = String(decoding: other.getTerminal().getBufferAsData(), as: UTF8.self).replacingOccurrences(of: "\u{0}", with: "")
        precondition(otherRecord.contains("没有可解读"), otherRecord)
        let followUp = "它指的是哪个文件"
        other.insertText(followUp, replacementRange: insertion)
        other.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await until { other.conversation == nil && other.conversationMemory.turns(for: settings.configuration).last?.answer == "请先提供文件名。" }
        other.isSelected = false
        view.isSelected = true
        window.makeFirstResponder(view)
        type(followUp)
        enter()
        try await until { view.conversation == nil && transcript().contains("刚才找的是 ryssh-missing-fixture。") }
        precondition(executions == 1)

        type("再查一次这个目录的用量")
        enter()
        try await until { transcript().components(separatedBy: "按 Y 执行").count == 7 }
        precondition(executions == 1)
        press("y")
        try await until { executions == 2 && view.conversation == nil }
        type("解释上一条命令的输出")
        enter()
        try await until { view.conversation == nil && transcript().contains("上条命令成功统计了用量。") }
        precondition(executions == 2)

        type("echo )")
        enter()
        try await until { view.atPrompt && view.lastManualCommand?.command == "echo )" }
        let syntax = view.lastManualCommand!
        precondition(syntax.exitCode == (shell == "bash" ? 2 : 1))
        precondition(syntax.output.starts(with: shell + ": ") && syntax.output.contains("error") && !syntax.output.contains("qa$"))
        type("解释刚才的语法错误")
        enter()
        try await until { view.conversation == nil && transcript().contains("右括号没有匹配的左括号。") }
        precondition(executions == 2)

        if shell == "bash" {
            type("HISTCONTROL=ignoreboth")
            enter()
            try await until { view.atPrompt }
            for _ in 0..<2 {
                type("echo )")
                enter()
                try await until { view.atPrompt && view.lastManualCommand?.command == "echo )" }
                precondition(view.lastManualCommand?.output.contains("syntax error") == true)
            }
            for _ in 0..<2 {
                type("ls missing-again")
                enter()
                try await until { view.atPrompt && view.lastManualCommand?.command == "ls missing-again" }
                precondition(view.lastManualCommand?.exitCode != 0)
            }
            type(" ls hidden-file")
            enter()
            try await until { view.atPrompt }
            precondition(view.lastManualCommand == nil)
        }
    }
}
