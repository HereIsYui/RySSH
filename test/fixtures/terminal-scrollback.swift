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
        let home = CommandLine.arguments[2], shell = CommandLine.arguments[3]
        let token = view.promptToken
        let startup = Process(), output = Pipe()
        startup.executableURL = URL(fileURLWithPath: CommandLine.arguments[4])
        startup.arguments = ["--input-type=module", "-e",
            "import {querySessionCommand} from './src/terminal-session.js'; process.stdout.write(querySessionCommand(process.argv[1]))", token]
        startup.standardOutput = output
        try startup.run()
        let command = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        startup.waitUntilExit()
        precondition(startup.terminationStatus == 0)
        let env = ["TERM=xterm-256color", "PATH=/usr/bin:/bin", "HOME=" + home, "SHELL=/bin/" + shell, "LANG=en_US.UTF-8"]
        view.startProcess(executable: "/bin/sh", args: ["-c", command], environment: env)
        defer { view.terminate() }
        func transcript() -> String {
            String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).replacingOccurrences(of: "\u{0}", with: "")
        }
        func until(_ predicate: () -> Bool) async throws {
            for _ in 0..<250 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            fatalError("Unexpected terminal record: " + transcript())
        }
        let suite = "local.ryssh.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AIModelSettings(defaults: defaults, vault: AIKeyVault(directory:
            URL(fileURLWithPath: home).appendingPathComponent("credentials")))
        try settings.save(baseURL: CommandLine.arguments[1], model: "fixture", newKey: "")
        let host = Host(name: "fixture", alias: "test", hostname: nil, username: nil, identityFile: nil,
                        configFile: nil, port: nil, auth: "key", services: [])
        var executions = 0
        view.onQuestion = { text, directory in
            precondition(directory == home + "/work-phone-backups", "Incorrect cwd: " + (directory ?? "nil"))
            let exchange = TerminalConversation(terminal: view, host: host, endpoint: "test", directory: directory,
                settings: settings, inspect: { _ in fatalError("Unexpected inspection") },
                run: { _, command in
                    precondition(command == "du -sh .")
                    executions += 1
                    return RemoteCommandResult(stdout: "\u{1b}[2J408M  .\n", stderr: "", exitCode: 0, truncated: false)
                })
            view.beginConversation(exchange, question: text)
        }
        let question = "查一下这个目录的磁盘占用"
        func ask() {
            view.insertText(question, replacementRange: NSRange(location: NSNotFound, length: 0))
            let field = view.subviews.compactMap { $0 as? NSTextField }.first!
            let editor = window.fieldEditor(true, for: field) as! NSTextView
            editor.string = question
            precondition(view.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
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
        press("n")
        try await until { view.conversation == nil && view.atPrompt }
        precondition(transcript().contains("已取消") && executions == 0)
        ask()
        try await until { transcript().components(separatedBy: "按 Y 执行").count == 3 }
        press("y")
        press("y")
        try await until { view.conversation == nil && view.atPrompt }
        precondition(executions == 1)
        let tail = transcript().components(separatedBy: "当前目录占用约 408M。").last!
        precondition(tail.contains("fixture-host") && tail.contains("qa$ "), "Missing multiline prompt: " + tail)
        view.send(source: view, data: Array("printf 'shell-%s\\n' resumed\r".utf8)[...])
        try await until { transcript().contains("shell-resumed") }
        try await until { view.atPrompt }
        // A program reading stdin must still receive Chinese text literally.
        view.send(source: view, data: Array("IFS= read -r reply; printf 'literal-%s\\n' \"$reply\"\r".utf8)[...])
        view.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.send(source: view, data: [13])
        try await until { transcript().contains("literal-你好") && view.atPrompt }
        precondition(view.conversation == nil)
        if shell == "zsh" {
            // The command outlasts the type-ahead window. ZLE must recover the
            // locally entered sentence before treating it as an executable.
            view.send(source: view, data: Array("sleep 0.8\r".utf8)[...])
            view.insertText(question, replacementRange: NSRange(location: NSNotFound, length: 0))
            view.send(source: view, data: [13])
            try await until { view.subviews.contains { $0 is NSTextField } }
            let field = view.subviews.compactMap { $0 as? NSTextField }.first!
            let editor = window.fieldEditor(true, for: field) as! NSTextView
            precondition(editor.string == question && view.conversation == nil)
            precondition(view.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
            try await until { transcript().components(separatedBy: "按 Y 执行").count == 4 }
            press("n")
            try await until { view.conversation == nil && view.atPrompt }
        }
        let record = transcript()
        precondition(!record.contains("command not found"))
        for line in [question, "du -sh .", "408M  .", "退出码 0", "当前目录占用约 408M。", "shell-resumed"] {
            precondition(record.contains(line), "Missing transcript text: " + line)
        }
    }
}
