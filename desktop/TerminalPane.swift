import AppKit
import Darwin
import SwiftUI
import SwiftTerm

struct TerminalPane: View {
    @EnvironmentObject private var workspace: Workspace
    @EnvironmentObject private var settings: AIModelSettings
    let host: Host
    @ObservedObject var progress: SSHConnectionProgress
    var verify = false
    var isActive = true
    var onClose: (() -> Void)?
    let onFiles: (Host) -> Void

    @State private var savedLogin: Host?
    @State private var attempt = 0
    @State private var verifyNext: Bool?
    private var ended: String? { progress.ended }
    @State private var chineseQueries = true
    @State private var showQueryHelp = false
    @State private var showLogs = false
    @StateObject private var inputTarget = TerminalInputTarget()

    private var queryRequested: Bool { chineseQueries }
    private var hasTerminal: Bool { progress.phase == .ready }

    private var endpoint: String {
        if let alias = host.alias { return alias }
        guard let address = host.hostname else { return "" }
        let user = host.username.map { $0 + "@" } ?? ""
        let port = host.port ?? 22
        let display = address.contains(":") ? "[\(address)]" : address
        return user + display + ":" + String(port)
    }

    var body: some View {
        ZStack {
            // Reserve the footer from the start so the first prompt already
            // uses the final PTY dimensions.
            VStack(spacing: 0) {
                EmbeddedTerminal(host: savedLogin ?? host, verify: verifyNext ?? verify, chineseQueries: queryRequested,
                                 isActive: isActive && ended == nil, ready: hasTerminal, inputTarget: inputTarget,
                                 progress: progress, onQuestion: openQuestion) { code, message in
                    inputTarget.terminal?.conversation?.cancel("SSH 会话已结束。")
                    let reason = message ?? (code == 0 ? "SSH 会话已结束" : "SSH 连接已断开")
                    progress.end(reason, clean: code == 0)
                }
                .id(attempt)
                .padding(.leading, 16).padding(.top, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                terminalBar.disabled(!hasTerminal)
            }
            .opacity(hasTerminal ? 1 : 0)
            .allowsHitTesting(hasTerminal)
            .accessibilityHidden(!hasTerminal)
            if !hasTerminal {
                SSHConnectionPanel(progress: progress, title: host.name, endpoint: endpoint,
                                   onClose: onClose, onRetry: { reconnect(verify: false) },
                                   onVerify: { reconnect(verify: true) })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TerminalTheme.canvas)
        .environment(\.colorScheme, .dark)
        .onChange(of: isActive) { _, active in
            if !active {
                showLogs = false
                showQueryHelp = false
            }
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.ryssh.sshPrompt"))) { note in
            guard ended == nil, let terminal = inputTarget.terminal,
                  note.object as? String == terminal.promptToken,
                  let state = note.userInfo?["state"] as? String else { return }
            progress.prompt(state)
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.ryssh.passwordSaved"))) { note in
            guard let token = note.object as? String, token == inputTarget.terminal?.promptToken else { return }
            savedLogin = Host(name: host.name, alias: host.alias, hostname: host.hostname, username: host.username,
                              identityFile: host.identityFile, configFile: host.configFile, port: host.port,
                              auth: "keychain", services: host.services, keyLabel: host.keyLabel)
            Task { await workspace.reload() }
        }
    }

    private var terminalBar: some View {
        HStack(spacing: 8) {
            Circle().fill(progress.connectionColor).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(progress.shortStatus)
                .foregroundStyle(progress.connectionColor).fixedSize()
            Text(progress.failure ?? endpoint)
                .font(.system(size: 12, design: progress.failure == nil ? .monospaced : .default))
                .lineLimit(1).truncationMode(.middle).help(ended ?? endpoint)
            if ended == nil, let state = inputTarget.questionState {
                separator
                Text(state.hint).foregroundStyle(TerminalTheme.accent).fixedSize()
            } else if ended == nil, let directory = inputTarget.directory {
                separator
                Image(systemName: "folder").accessibilityHidden(true)
                Text(directory).font(.system(size: 12, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).help(directory)
                    .accessibilityLabel("当前目录 " + directory).layoutPriority(-1)
            } else if ended == nil && (inputTarget.plain || !queryRequested) {
                separator
                Text("普通 SSH")
            }
            Spacer(minLength: 6)
            if ended != nil {
                Button { reconnect(verify: false) } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }
                .foregroundStyle(TerminalTheme.accent).buttonStyle(TerminalButtonStyle(filled: true))
            } else {
                Button { onFiles(savedLogin ?? host) } label: {
                    Label("SFTP", systemImage: "folder")
                }
                .help("打开此服务器的 SFTP 文件")
                Button { inputTarget.terminal?.openQuestionEditor() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                        Text("问 AI")
                        Text("⌘I").font(.system(size: 11))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(TerminalTheme.accent.opacity(0.4)) }
                    }
                    .foregroundStyle(TerminalTheme.accent)
                }
                .keyboardShortcut("i", modifiers: .command)
                .help(inputTarget.integrationDetected ? "在空白提示符直接输入中文，或按 ⌘I" : "在当前终端提问（⌘I）")
            }
            separator
            Button { showLogs.toggle() } label: { Image(systemName: "list.bullet.rectangle") }
                .help("查看连接日志").accessibilityLabel("查看连接日志")
                .popover(isPresented: $showLogs, arrowEdge: .bottom) {
                    SSHConnectionLog(entries: progress.entries).frame(width: 330).padding(12)
                }
            Button { showQueryHelp.toggle() } label: { Image(systemName: "questionmark.circle") }
                .help("查看连接选项和中文问法").accessibilityLabel("终端帮助")
                .popover(isPresented: $showQueryHelp, arrowEdge: .bottom) { queryHelp }
        }
        .disabled(!isActive)
        .buttonStyle(TerminalButtonStyle())
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(TerminalTheme.muted)
        .padding(.leading, 16).padding(.trailing, 10).frame(height: 35)
        .background(TerminalTheme.bar)
        .overlay(alignment: .top) { Rectangle().fill(TerminalTheme.line).frame(height: 1) }
    }

    private var separator: some View {
        Rectangle().fill(TerminalTheme.line).frame(width: 1, height: 14).padding(.horizontal, 4)
    }

    private var queryHelp: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("在终端里用中文提问").font(.headline)
            Text("命令报错后，在 Bash 或 zsh 的空白提示符问「刚才为什么报错？」。同一个 SSH 标签里可以接着追问。需要运行新命令时，按 E 修改，回车核对，按 Y 执行。")
                .font(.callout)
            Text("用英文或在普通 SSH 会话中提问可按 ⌘I。等待提示符时，按 ⌥↩ 可将输入的原文交给前台程序。")
                .font(.callout)
            Divider()
            if ended != nil {
                Button(queryRequested ? "在此用普通 SSH 重连" : "在此用中文查询重连") {
                    showQueryHelp = false
                    reconnect(verify: false, queries: !queryRequested)
                }
                .buttonStyle(DeskButtonStyle(primary: false))
            }
            Button {
                showQueryHelp = false
                do { try workspace.openTerminal(savedLogin ?? host) }
                catch { workspace.errorMessage = error.localizedDescription }
            } label: { Label("在系统终端打开普通 SSH", systemImage: "arrow.up.forward.app") }
            .buttonStyle(DeskButtonStyle(primary: false))
        }
        .padding(16).frame(width: 305)
    }

    private func openQuestion(_ text: String, directory: String?) {
        guard isActive, hasTerminal, ended == nil, let terminal = inputTarget.terminal else { return }
        let target = savedLogin ?? host
        let exchange = TerminalConversation(terminal: terminal, host: target, endpoint: endpoint, directory: directory,
                                           settings: settings, inspect: { kind in try await workspace.inspect(target, kind: kind) },
                                           run: { target, command in
                                               try await workspace.executeReviewed(target, command: command, directory: directory)
                                           })
        terminal.beginConversation(exchange, question: text)
    }

    private func reconnect(verify: Bool, queries: Bool? = nil) {
        inputTarget.terminal = nil
        inputTarget.directory = nil
        showLogs = false
        progress.reset()
        inputTarget.integrationDetected = false
        inputTarget.questionState = nil
        inputTarget.plain = false
        verifyNext = verify
        if let queries { chineseQueries = queries }
        attempt += 1
    }
}

@MainActor
private final class TerminalInputTarget: ObservableObject {
    @Published var directory: String?
    @Published var integrationDetected = false
    @Published var questionState: TerminalQuestionState?
    @Published var plain = false
    weak var terminal: SessionTerminalView?
}

private struct EmbeddedTerminal: NSViewRepresentable {
    let host: Host
    let verify: Bool
    let chineseQueries: Bool
    let isActive: Bool
    let ready: Bool
    let inputTarget: TerminalInputTarget
    let progress: SSHConnectionProgress
    let onQuestion: (String, String?) -> Void
    let onExit: (Int32?, String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onExit: onExit) }

    func makeNSView(context: Context) -> SessionTerminalView {
        let terminal = SessionTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 420))
        terminal.isSelected = isActive
        terminal.readyForQuestions = ready
        terminal.onQuestion = onQuestion
        terminal.plainShell = !chineseQueries
        terminal.appearance = NSAppearance(named: .darkAqua)
        terminal.caretColor = .systemMint
        terminal.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        let palette: [UInt32] = [
            0x242937, 0xED8391, 0x79CBA4, 0xDEBD7E, 0x85ABEF, 0xBE9DE6, 0x72C5D3, 0xCAD1DF,
            0x818BA1, 0xFF9FAA, 0x9BE2BB, 0xF4D699, 0xA3C3FF, 0xD4B5F6, 0x97E2E8, 0xF3F5FA
        ]
        terminal.installColors(palette.map { rgb in
            func channel(_ shift: Int) -> UInt16 { UInt16((rgb >> shift) & 255) * 257 }
            return SwiftTerm.Color(red: channel(16), green: channel(8), blue: channel(0))
        })
        terminal.nativeBackgroundColor = TerminalTheme.background
        terminal.nativeForegroundColor = NSColor(srgbRed: 0.91, green: 0.92, blue: 0.95, alpha: 1)
        terminal.setAccessibilityLabel("SSH 终端，\(host.name)")
        inputTarget.terminal = terminal
        terminal.onQuestionState = { [weak inputTarget, weak terminal] state in
            guard let terminal, inputTarget?.terminal === terminal else { return }
            inputTarget?.questionState = state
        }
        terminal.onPlainShell = { [weak inputTarget, weak terminal] in
            guard let terminal, inputTarget?.terminal === terminal else { return }
            inputTarget?.directory = nil
            inputTarget?.plain = true
        }
        terminal.onDirectory = { [weak inputTarget, weak terminal] path in
            guard let terminal, inputTarget?.terminal === terminal, inputTarget?.directory != path else { return }
            inputTarget?.directory = path
        }
        terminal.onConnectionEvent = { [weak inputTarget, weak terminal, weak progress] event in
            guard let terminal, inputTarget?.terminal === terminal else { return }
            progress?.receive(event)
        }
        terminal.onIntegrationDetected = { [weak inputTarget, weak terminal, weak progress] in
            guard let terminal, inputTarget?.terminal === terminal else { return }
            inputTarget?.integrationDetected = true
            progress?.receive("ready")
        }
        terminal.observePrompt()
        context.coordinator.start(terminal, host: host, verify: verify, chineseQueries: chineseQueries)
        return terminal
    }

    func updateNSView(_ terminal: SessionTerminalView, context: Context) {
        terminal.onQuestion = onQuestion
        context.coordinator.onExit = onExit
        let wasInteractive = terminal.isSelected && terminal.readyForQuestions
        terminal.isSelected = isActive
        terminal.readyForQuestions = ready
        if isActive && ready && !wasInteractive {
            terminal.window?.makeFirstResponder(terminal)
            Task { @MainActor [weak terminal] in terminal?.resolvePromptInput() }
        } else if !isActive && wasInteractive {
            terminal.conversation?.cancel("已切换会话，本次提问已结束。")
            terminal.discardQuestion()
            if terminal.hasMarkedText() {
                terminal.inputContext?.discardMarkedText()
                terminal.unmarkText()
            }
            if terminal.window?.firstResponder === terminal {
                terminal.window?.makeFirstResponder(nil)
            }
        }
    }

    static func dismantleNSView(_ terminal: SessionTerminalView, coordinator: Coordinator) {
        terminal.discardQuestion()
        terminal.conversation?.cancel("会话已关闭。")
        coordinator.close()
    }

    @MainActor
    final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        var onExit: (Int32?, String?) -> Void
        private weak var terminal: LocalProcessTerminalView?
        private var closed = false
        private var finished = false

        init(onExit: @escaping (Int32?, String?) -> Void) { self.onExit = onExit }

        func start(_ terminal: SessionTerminalView, host: Host, verify: Bool, chineseQueries: Bool) {
            self.terminal = terminal
            terminal.processDelegate = self
            NotificationCenter.default.addObserver(self, selector: #selector(close),
                name: NSApplication.willTerminateNotification, object: nil)
            do {
                let invocation = try Workspace.terminalCommand(host, verify: verify, chineseQueries: chineseQueries)
                var env = ProcessInfo.processInfo.environment
                env["TERM"] = "xterm-256color"
                env["COLORTERM"] = "truecolor"
                env["RYSSH_PROMPT_TOKEN"] = terminal.promptToken
                env["RYSSH_CONNECTION_TOKEN"] = terminal.connectionToken
                if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
                terminal.startProcess(executable: invocation.executable, args: invocation.arguments,
                                      environment: env.map { "\($0.key)=\($0.value)" })
                if !terminal.process.running {
                    finishLater(code: nil, message: "无法启动 SSH 终端进程。")
                }
            } catch {
                finishLater(code: nil, message: error.localizedDescription)
            }
        }

        @objc func close() {
            guard !closed else { return }
            closed = true
            NotificationCenter.default.removeObserver(self)
            guard let terminal else { return }
            terminal.processDelegate = nil
            guard !finished, terminal.process.running else { return }
            // forkpty creates a session/process group for the CLI and its SSH child.
            let pid = terminal.process.shellPid
            if pid > 1, getpgid(pid) == pid { _ = kill(-pid, SIGHUP) }
            terminal.terminate()
            // Removing the view may deallocate SwiftTerm's process observer
            // before it reaps the CLI. Another observer may win this wait.
            if pid > 1 {
                DispatchQueue.global(qos: .utility).async {
                    var status: Int32 = 0
                    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                }
            }
        }

        private nonisolated func finishLater(code: Int32?, message: String?) {
            Task { @MainActor [weak self] in
                guard let self, !self.closed, !self.finished else { return }
                self.finished = true
                self.onExit(code, message)
            }
        }

        nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
            // SwiftTerm 1.10 returns waitpid's raw status on the macOS forkpty path.
            let code = exitCode.map { status in
                (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            }
            finishLater(code: code, message: nil)
        }

        nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    }
}
