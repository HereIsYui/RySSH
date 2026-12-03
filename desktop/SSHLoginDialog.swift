import AppKit

// OpenSSH starts this short-lived process with a pipe on stdout.
@MainActor
enum SSHLoginDialog {
    static func run() -> Int32 {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 3, let json = env["RYSSH_LOGIN_TARGET"],
              let host = try? JSONDecoder().decode(Host.self, from: Data(json.utf8)) else { return 1 }
        let prompt = CommandLine.arguments[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = SSHAskpassPrompt(prompt, hint: env["SSH_ASKPASS_PROMPT"])
        guard kind != .silent else { return 1 }
        let token = env["RYSSH_PROMPT_TOKEN"]
        let target = [host.username, host.alias ?? host.hostname].compactMap { $0 }.joined(separator: "@")
        let title = host.name + " · " + target + (host.port.map { ":\($0)" } ?? "")
        let login = BatchPasswordStore.isEligible(host) && prompt == target + "'s password:"
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.window.title = "RySSH"
        switch kind {
        case .trust(let detail):
            postPromptState("trustRequired", detail: "等待核对服务器指纹", token: token)
            alert.messageText = "核对服务器指纹"
            alert.informativeText = title + "\n\n" + detail + "\n\n请确认指纹与你从服务器控制台或管理员处取得的一致。"
            alert.addButton(withTitle: "信任并连接")
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            if alert.runModal() == .alertFirstButtonReturn {
                postPromptState("resumed", detail: "已确认服务器指纹，继续连接", token: token)
                return respond(Data("yes".utf8))
            }
            postPromptState("cancelled", detail: "已取消服务器指纹确认", token: token)
            return respond(Data("no".utf8))
        case .confirm(let detail):
            postPromptState("authRequired", detail: "等待确认 SSH 请求", token: token)
            alert.messageText = "允许这次 SSH 请求？"
            alert.informativeText = title + "\n\n" + detail
            alert.addButton(withTitle: "允许")
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            if alert.runModal() == .alertFirstButtonReturn {
                postPromptState("resumed", detail: "继续验证身份", token: token)
                return respond(Data("yes".utf8))
            }
            postPromptState("cancelled", detail: "已取消 SSH 验证", token: token)
            return 1
        case .silent:
            return 1
        case .secret:
            break
        }

        postPromptState("authRequired", detail: login ? "等待输入 SSH 密码" : "等待输入 SSH 验证信息", token: token)
        alert.messageText = login ? "登录服务器" : "SSH 身份验证"
        alert.informativeText = login ? title : title + "\n\n" + prompt
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = login ? "SSH 登录密码" : "输入口令或验证码"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "仅本次使用")
        if login { alert.addButton(withTitle: "加密保存并连接") }
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let choice = alert.runModal()
        let save = login && choice == .alertSecondButtonReturn
        guard save || choice == .alertFirstButtonReturn else {
            postPromptState("cancelled", detail: "已取消 SSH 验证", token: token)
            return 1
        }
        let data = Data(field.stringValue.utf8)
        field.stringValue = ""
        guard !data.isEmpty else {
            postPromptState("cancelled", detail: "未填写 SSH 验证信息", token: token)
            return 1
        }
        if save {
            do {
                try changePasswordMode(host, apply: false)
                try BatchPasswordStore.replacePassword(data, for: host)
                try changePasswordMode(host, apply: true)
                if let token {
                    DistributedNotificationCenter.default().postNotificationName(
                        Notification.Name("local.ryssh.passwordSaved"), object: token,
                        userInfo: nil, deliverImmediately: true)
                }
            } catch {
                let failure = NSAlert(error: error)
                failure.runModal()
                postPromptState("cancelled", detail: "SSH 密码保存未完成", token: token)
                return 1
            }
        }
        postPromptState("resumed", detail: "继续验证身份", token: token)
        return respond(data)
    }

    private static func postPromptState(_ state: String, detail: String, token: String?) {
        guard let token, token.utf8.count == 32,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("local.ryssh.sshPrompt"), object: token,
            userInfo: ["state": state, "detail": detail], deliverImmediately: true)
    }

    private static func respond(_ data: Data) -> Int32 {
        FileHandle.standardOutput.write(data + Data([10]))
        return 0
    }

    private static func changePasswordMode(_ host: Host, apply: Bool) throws {
        guard let runtime = Bundle.main.resourceURL?.appendingPathComponent("runtime") else { throw CocoaError(.fileNoSuchFile) }
        let check = Process(), output = Pipe()
        check.executableURL = runtime.appendingPathComponent("node")
        check.arguments = [runtime.appendingPathComponent("bin/ryssh.js").path, "host", "password-target", host.name,
                           "--hostname", host.hostname ?? "", "--user", host.username ?? "",
                           "--port", String(host.port ?? 22), "--auth", host.auth] + (apply ? ["--apply"] : [])
        check.standardOutput = output
        try check.run()
        let value = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        check.waitUntilExit()
        guard check.terminationStatus == 0, value == "ready" || (!apply && value == "eligible") else {
            throw NSError(domain: "RySSH", code: 1, userInfo: [NSLocalizedDescriptionKey: "登录配置已变化，请重新打开此主机。"])
        }
    }
}
