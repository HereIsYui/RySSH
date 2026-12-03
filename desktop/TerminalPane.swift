import AppKit
import Darwin
import SwiftUI
import SwiftTerm

private let terminalBackground = NSColor(srgbRed: 0.071, green: 0.083, blue: 0.121, alpha: 1)

struct TerminalPane: View {
    @EnvironmentObject private var workspace: Workspace
    @EnvironmentObject private var settings: AIModelSettings
    let host: Host
    var verify = false
    var isActive = true
    var onExit: ((Int32?) -> Void)?
    var onClose: (() -> Void)?

    @State private var savedLogin: Host?
    @State private var attempt = 0
    @State private var verifyNext: Bool?
    @State private var ended: String?
    @State private var chineseQueries = true
    @State private var showQueryHelp = false
    @State private var showLogs = false
    @StateObject private var progress = SSHConnectionProgress()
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
        VStack(spacing: 0) {
            ZStack {
                EmbeddedTerminal(host: host, verify: verifyNext ?? verify, chineseQueries: queryRequested,
                                 isActive: isActive && hasTerminal && ended == nil, inputTarget: inputTarget,
                                 progress: progress, onQuestion: openQuestion) { code, message in
                    inputTarget.terminal?.conversation?.cancel("SSH 会话已结束。")
                    let reason = progress.failure ?? message ?? (code == 0 ? "SSH 会话已结束" : "SSH 连接已断开")
                    progress.end(reason)
                    ended = reason
                    onExit?(code)
                }
                .id(attempt)
                .padding(.leading, 12).padding(.top, 9)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: terminalBackground))
                .opacity(hasTerminal ? 1 : 0)
                .allowsHitTesting(hasTerminal)
                .accessibilityHidden(!hasTerminal)
                if !hasTerminal {
                    SSHConnectionPanel(progress: progress, title: host.name, endpoint: endpoint,
                                       ended: ended, onClose: onClose,
                                       onRetry: { reconnect(verify: false) }, onVerify: { reconnect(verify: true) })
                }
            }
            if hasTerminal { terminalBar }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                Circle()
                    .fill(ended == nil ? Color.mint : Color.orange)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(ended ?? endpoint).lineLimit(1).truncationMode(.middle).help(ended ?? endpoint)
                    .accessibilityLabel(ended ?? "已连接 " + endpoint)
            }
            Spacer(minLength: 10)
            if ended != nil {
                Button("重新连接") { reconnect(verify: false) }
                    .buttonStyle(.plain)
            } else {
                Button { inputTarget.terminal?.editQuestion("") } label: {
                    Label("终端提问", systemImage: "sparkles")
                }
                .keyboardShortcut("i", modifiers: .command)
                .buttonStyle(.plain).disabled(!isActive)
                .help(inputTarget.integrationDetected ? "在空白提示符直接输入中文，或按 ⌘I" : "在当前终端提问（⌘I）")
            }
            Button { showLogs.toggle() } label: { Image(systemName: "list.bullet.rectangle") }
                .buttonStyle(.plain).help("查看连接日志").accessibilityLabel("查看连接日志")
                .popover(isPresented: $showLogs, arrowEdge: .bottom) {
                    SSHConnectionLog(entries: progress.entries).frame(width: 330).padding(12)
                }
            Button { showQueryHelp.toggle() } label: { Image(systemName: "questionmark.circle") }
                .buttonStyle(.plain).help("查看连接选项和中文问法").accessibilityLabel("终端帮助")
                .popover(isPresented: $showQueryHelp, arrowEdge: .bottom) { queryHelp }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Color(white: 0.82))
        .padding(.horizontal, 13).frame(height: 29)
        .background(Color(red: 0.115, green: 0.128, blue: 0.168))
    }

    private var queryHelp: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("在终端里用中文提问").font(.headline)
            Text("在 Bash 或 zsh 的空白提示符直接输入中文，再按回车生成建议。核对命令后按 Y 执行，按 N 取消。命令输出和中文回答会留在终端记录中。普通终端界面也可按 ⌘I 提问。")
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
                do { try workspace.openTerminal(host) }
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
        ended = nil
        showLogs = false
        progress.reset()
        inputTarget.integrationDetected = false
        verifyNext = verify
        if let queries { chineseQueries = queries }
        attempt += 1
    }
}

@MainActor
private final class TerminalInputTarget: ObservableObject {
    @Published var integrationDetected = false
    weak var terminal: SessionTerminalView?
}

final class SessionTerminalView: LocalProcessTerminalView, NSTextFieldDelegate {
    var isSelected = true
    let promptToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let connectionToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var onConnectionEvent: ((String) -> Void)?
    private var awaitingPrompt = true
    private struct EarlyInput {
        var text = ""
        var bytes = [UInt8]()
        var submitted = false
    }
    private var earlyInput: EarlyInput?
    private var inputTimeout: Task<Void, Never>?
    private var sentChineseLine = ""
    private var submittedChineseLine: String?
    private var recoveredQuestion: String?

    private weak var promptStart: BufferLine?
    private weak var promptLine: BufferLine?
    private var promptColumn = 0

    // ZLE reports line editing independently of the drawn prompt. Themes can
    // replace PROMPT or move the cursor while the same empty line is active.
    private var emptyZshEditor = false
    var onIntegrationDetected: (() -> Void)?
    private var detectedIntegration = false
    var onQuestion: ((String, String?) -> Void)?
    private(set) var currentDirectory: String?
    private(set) var conversation: TerminalConversation?
    private var keyMonitor: Any?
    private var savedLines = [BufferLine]()
    private var savedColumn = 0
    private var savedBashPrompt = false
    private var deferredSSH = [UInt8]()

    func beginConversation(_ exchange: TerminalConversation, question: String) {
        let term = getTerminal()
        guard conversation == nil, !term.isCurrentBufferAlternate, isSelected, process.running else { return }
        scroll(toPosition: 1)
        let cursor = term.getCursorLocation()
        savedBashPrompt = promptLine != nil && atPrompt
        savedColumn = cursor.x
        let start = atPrompt ? (0...cursor.y).last { row in
            guard let promptStart else { return false }
            return term.getLine(row: row) === promptStart
        } : nil
        savedLines = ((start ?? cursor.y)...cursor.y).compactMap { row in term.getLine(row: row).map(BufferLine.init(from:)) }
        conversation = exchange
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.consumeReviewKey(event) else { return event }
            return nil
        }
        feed(text: "\u{1b}[K")
        writeLocalLine(question)
        exchange.start(question)
    }

    // Only local display receives these bytes. Strip terminal controls from
    // everything supplied by the user, model or remote command.
    func writeLocalLine(_ text: String) {
        let visible = RemoteCommandResult.visibleText(text).replacingOccurrences(of: "\n", with: "\r\n")
        feed(text: visible.hasSuffix("\r\n") ? visible : visible + "\r\n")
    }

    func endConversation() {
        guard conversation != nil else { return }
        conversation = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        let term = getTerminal()
        scroll(toPosition: 1)
        for (index, saved) in savedLines.enumerated() {
            if index > 0 { feed(text: "\r\n") }
            if let line = term.getLine(row: term.getCursorLocation().y) {
                line.copyFrom(saved, srcCol: 0, dstCol: 0, len: min(line.count, saved.count))
                if index == 0 { promptStart = line }
            }
        }
        let column = min(savedColumn, term.cols - 1)
        feed(text: "\r\u{1b}[\(column + 1)G")
        if savedBashPrompt { promptLine = term.getLine(row: term.getCursorLocation().y); promptColumn = column }
        savedLines.removeAll()
        if !deferredSSH.isEmpty {
            let queued = deferredSSH
            deferredSSH.removeAll()
            super.dataReceived(slice: queued[...])
        }
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        if let conversation {
            if deferredSSH.count + slice.count <= 64 * 1024 {
                deferredSSH.append(contentsOf: slice)
                return
            }
            conversation.cancel("SSH 有新的连续输出，已返回终端。")
        }
        super.dataReceived(slice: slice)
        resolvePromptInput()
    }

    func consumeReviewKey(_ event: NSEvent) -> Bool {
        guard let conversation, isSelected, let window, window.firstResponder === self,
              event.window === window, !event.modifierFlags.contains(.command) else { return false }
        guard !event.isARepeat else { return true }
        let flags = event.modifierFlags.intersection([.control, .command, .option])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == 53 || (key == "c" && flags == [.control]) { conversation.handle("escape") }
        else if flags.isEmpty { conversation.handle(key) }
        return true
    }

    var atPrompt: Bool {
        let term = getTerminal(), cursor = term.getCursorLocation()
        return isSelected && window != nil && process.running && !term.isCurrentBufferAlternate &&
            (emptyZshEditor || (promptLine != nil && promptLine === term.getLine(row: cursor.y) && cursor.x == promptColumn))
    }

    private static func startsChineseQuestion(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespaces).unicodeScalars.first?.properties.isIdeographic == true
    }

    private func beginChineseQuestion(_ text: String) -> Bool {
        guard onQuestion != nil, Self.startsChineseQuestion(text), atPrompt, currentDirectory != nil else { return false }
        editQuestion(text)
        return true
    }

    // An SSH prompt and its directory arrive asynchronously. Keep type-ahead
    // local briefly, including Return, until the shell identifies its editor.
    private func queueChinese(_ text: String, pasted: Bool) -> Bool {
        guard isSelected, onQuestion != nil, detectedIntegration, awaitingPrompt, earlyInput != nil || !atPrompt || currentDirectory == nil,
              !getTerminal().isCurrentBufferAlternate, !text.isEmpty,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              earlyInput != nil || Self.startsChineseQuestion(text)
        else { return false }
        var pending = earlyInput ?? EarlyInput()
        guard !pending.submitted, pending.text.utf8.count + text.utf8.count <= 8192 else { return false }
        pending.text += text
        if pasted && getTerminal().bracketedPasteMode {
            pending.bytes += EscapeSequences.bracketedPasteStart + Array(text.utf8) + EscapeSequences.bracketedPasteEnd
        } else { pending.bytes += text.utf8 }
        if earlyInput == nil {
            inputTimeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                guard let self else { return }
                if self.atPrompt { self.resolvePromptInput(requireDirectory: false) }
                else { self.flushEarlyInput() }
            }
        }
        earlyInput = pending
        return true
    }

    private func takeEarlyInput() -> EarlyInput? {
        inputTimeout?.cancel()
        inputTimeout = nil
        defer { earlyInput = nil }
        return earlyInput
    }

    private func flushEarlyInput() {
        guard let pending = takeEarlyInput(), isSelected, process.running else { return }
        forward(pending.bytes[...])
        sentChineseLine = pending.text
        if pending.submitted { forward([13]) }
    }

    private func resolvePromptInput(requireDirectory: Bool = true) {
        guard isSelected, conversation == nil, atPrompt, !requireDirectory || currentDirectory != nil else { return }
        if let pending = takeEarlyInput() {
            if pending.submitted { onQuestion?(pending.text, currentDirectory) }
            else { editQuestion(pending.text) }
        } else if let text = recoveredQuestion {
            recoveredQuestion = nil
            // The fallback reopens the locally typed draft. Only a new local
            // Return may submit it to the model.
            editQuestion(text)
        }
    }

    func resetInputRouting() {
        _ = takeEarlyInput()
        sentChineseLine = ""
        submittedChineseLine = nil
        recoveredQuestion = nil
    }

    private var questionField: NSTextField?
    private var questionDirectory: String?

    func editQuestion(_ initial: String) {
        guard isSelected, let window, process.running, conversation == nil else { return }
        guard !getTerminal().isCurrentBufferAlternate else { NSSound.beep(); return }
        if let questionField { window.makeFirstResponder(questionField); return }
        let screenRect = firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let caret = convert(window.convertFromScreen(screenRect), from: nil)
        let x = max(0, min(caret.minX, bounds.width - 170))
        let field = NSTextField(frame: NSRect(x: x, y: max(0, min(caret.minY - 2, bounds.height - 24)),
                                               width: max(100, bounds.width - x - 16), height: max(24, caret.height + 2)))
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = terminalBackground
        field.textColor = .systemMint
        field.font = font
        field.focusRingType = .none
        field.lineBreakMode = .byClipping
        field.autoresizingMask = [.width, .minYMargin]
        field.placeholderString = "输入问题，按回车预览命令"
        field.setAccessibilityLabel("当前 SSH 提示符的问题")
        field.stringValue = initial
        field.delegate = self
        questionField = field
        questionDirectory = atPrompt ? currentDirectory : nil
        addSubview(field)
        window.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: (initial as NSString).length, length: 0)
    }

    func discardQuestion() {
        questionField?.delegate = nil
        questionField?.removeFromSuperview()
        questionField = nil
        questionDirectory = nil
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let field = questionField, control === field, !textView.hasMarkedText() else { return false }
        let submit = selector == #selector(NSResponder.insertNewline(_:))
        guard submit || selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        let question = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = questionDirectory
        discardQuestion()
        window?.makeFirstResponder(self)
        if submit && !question.isEmpty { onQuestion?(question, directory) }
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField, field === questionField { discardQuestion() }
    }

    private func noteIntegration() {
        guard !detectedIntegration else { return }
        detectedIntegration = true
        onIntegrationDetected?()
    }

    private static func decodeDirectory(_ encoded: Substring) -> String? {
        guard let data = Data(base64Encoded: String(encoded)), let path = String(data: data, encoding: .utf8),
              path.hasPrefix("/"), !path.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.isDefaultIgnorableCodePoint
              }) else { return nil }
        return path
    }

    func observePrompt() {
        let connectionPrefix = "ryssh-" + connectionToken + ":"
        getTerminal().registerOscHandler(code: 782) { [weak self] bytes in
            guard bytes.count <= 96, let payload = String(bytes: bytes, encoding: .utf8),
                  payload.hasPrefix(connectionPrefix) else { return }
            self?.onConnectionEvent?(String(payload.dropFirst(connectionPrefix.count)))
        }
        let marker = Array(("ryssh-" + promptToken).utf8)
        let recoveryPrefix = "ryssh-" + promptToken + ":"
        getTerminal().registerOscHandler(code: 781) { [weak self] bytes in
            guard let self, self.isSelected, let local = self.submittedChineseLine, bytes.count <= 12000,
                  let payload = String(bytes: bytes, encoding: .utf8), payload.hasPrefix(recoveryPrefix),
                  let data = Data(base64Encoded: String(payload.dropFirst(recoveryPrefix.count))),
                  data == Data(local.utf8) else { return }
            self.recoveredQuestion = local
            self.submittedChineseLine = nil
        }
        getTerminal().registerOscHandler(code: 780) { [weak self] bytes in
            guard let self, self.awaitingPrompt, bytes.elementsEqual(marker) else { return }
            let term = self.getTerminal()
            self.promptStart = term.getLine(row: term.getCursorLocation().y)
        }
        let pathPrefix = "ryssh-" + promptToken + ":"
        getTerminal().registerOscHandler(code: 778) { [weak self] bytes in
            guard let self, self.awaitingPrompt, bytes.count <= 8192,
                  let text = String(bytes: bytes, encoding: .utf8), text.hasPrefix(pathPrefix) else { return }
            self.currentDirectory = Self.decodeDirectory(text.dropFirst(pathPrefix.count))
        }
        let editorPrefix = pathPrefix + "edit:"
        getTerminal().registerOscHandler(code: 779) { [weak self] bytes in
            guard let self, bytes.count <= 8192, let text = String(bytes: bytes, encoding: .utf8) else { return }
            if text == pathPrefix + "end" {
                self.emptyZshEditor = false
                self.currentDirectory = nil
            } else if self.awaitingPrompt, text.hasPrefix(editorPrefix) {
                self.emptyZshEditor = true
                self.currentDirectory = Self.decodeDirectory(text.dropFirst(editorPrefix.count))
                self.noteIntegration()
            }
        }
        getTerminal().registerOscHandler(code: 777) { [weak self] bytes in
            guard let self, self.awaitingPrompt, bytes.elementsEqual(marker) else { return }
            let terminal = self.getTerminal()
            let cursor = terminal.getCursorLocation()
            // A BufferLine follows the prompt as scrollback advances.
            self.promptLine = terminal.getLine(row: cursor.y)
            self.promptColumn = cursor.x
            self.noteIntegration()
        }
    }

    // Device-status replies originate in the terminal emulator, not the
    // keyboard. A theme asking for the cursor position must not disarm input.
    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        super.send(source: self, data: data)
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard conversation == nil else { return }
        if earlyInput != nil, data.count == 1, data.first == 13 || data.first == 10 {
            earlyInput?.submitted = true
            return
        }
        flushEarlyInput()
        forward(data)
    }

    private func forward(_ data: ArraySlice<UInt8>) {
        if data.elementsEqual([13]) || data.elementsEqual([10]) {
            submittedChineseLine = sentChineseLine.isEmpty ? nil : sentChineseLine
            sentChineseLine = ""
        } else if !data.elementsEqual(EscapeSequences.bracketedPasteStart) && !data.elementsEqual(EscapeSequences.bracketedPasteEnd) {
            submittedChineseLine = nil
            if detectedIntegration, let text = String(bytes: data, encoding: .utf8),
               !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
               !sentChineseLine.isEmpty || (awaitingPrompt && Self.startsChineseQuestion(text)),
               sentChineseLine.utf8.count + data.count <= 8192 { sentChineseLine += text }
            else { sentChineseLine = "" }
        }
        // A redraw can print PS1 again while editing. A new empty line can
        // only be recognized after submitting or interrupting the old one.
        emptyZshEditor = false
        promptStart = nil
        promptLine = nil
        currentDirectory = nil
        awaitingPrompt = data.last == 13 || data.last == 10 || data.last == 3
        super.send(source: self, data: data)
    }

    func fill(_ command: String) -> Bool {
        guard atPrompt, !hasMarkedText(), getTerminal().bracketedPasteMode else { return false }
        // AICommandClient already validated the printable single line.
        // Use Readline's paste mode so editor key bindings do not interpret it.
        let bytes = EscapeSequences.bracketedPasteStart + Array(command.utf8) + EscapeSequences.bracketedPasteEnd
        send(source: self, data: bytes[...])
        window?.makeFirstResponder(self)
        return true
    }
    // Only committed input goes to SwiftTerm. AppKit can query its current
    // composition without echoing it in the terminal or a password prompt.
    private var composition = NSAttributedString(string: "")
    private var compositionSelection = NSRange(location: 0, length: 0)

    override func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composition = (value as? NSAttributedString) ?? NSAttributedString(string: value as? String ?? "")
        let start = max(0, min(selectedRange.location, composition.length))
        compositionSelection = NSRange(location: start, length: max(0, min(selectedRange.length, composition.length - start)))
    }

    override func hasMarkedText() -> Bool { composition.length > 0 }

    override func markedRange() -> NSRange {
        NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: composition.length)
    }

    override func selectedRange() -> NSRange { hasMarkedText() ? compositionSelection : super.selectedRange() }

    override func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location >= 0, range.location < composition.length, range.length >= 0 else { return nil }
        let part = NSRange(location: range.location, length: min(range.length, composition.length - range.location))
        actualRange?.pointee = part
        return composition.attributedSubstring(from: part)
    }

    override func unmarkText() {
        composition = NSAttributedString(string: "")
        compositionSelection = NSRange(location: 0, length: 0)
    }

    override func insertText(_ value: Any, replacementRange: NSRange) {
        unmarkText()
        guard conversation == nil else { return }
        if let text = (value as? NSAttributedString)?.string ?? (value as? String) {
            if queueChinese(text, pasted: false) || beginChineseQuestion(text) { return }
            super.insertText(text, replacementRange: replacementRange)
        }
    }

    override func paste(_ sender: Any) {
        guard conversation == nil else { return }
        if let text = NSPasteboard.general.string(forType: .string), queueChinese(text, pasted: true) || beginChineseQuestion(text) { return }
        super.paste(sender)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { resetInputRouting(); discardQuestion(); unmarkText() }
        if isSelected { window?.makeFirstResponder(self) }
    }
}

private struct EmbeddedTerminal: NSViewRepresentable {
    let host: Host
    let verify: Bool
    let chineseQueries: Bool
    let isActive: Bool
    let inputTarget: TerminalInputTarget
    let progress: SSHConnectionProgress
    let onQuestion: (String, String?) -> Void
    let onExit: (Int32?, String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onExit: onExit) }

    func makeNSView(context: Context) -> SessionTerminalView {
        let terminal = SessionTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 420))
        terminal.isSelected = isActive
        terminal.onQuestion = onQuestion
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
        terminal.nativeBackgroundColor = terminalBackground
        terminal.nativeForegroundColor = NSColor(srgbRed: 0.91, green: 0.92, blue: 0.95, alpha: 1)
        terminal.setAccessibilityLabel("SSH 终端，\(host.name)")
        inputTarget.terminal = terminal
        terminal.onConnectionEvent = { [weak progress] event in progress?.receive(event) }
        terminal.onIntegrationDetected = { [weak inputTarget, weak progress] in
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
        if terminal.isSelected != isActive {
            terminal.isSelected = isActive
            if isActive {
                terminal.window?.makeFirstResponder(terminal)
            } else {
                terminal.conversation?.cancel("已切换会话，本次提问已结束。")
                terminal.resetInputRouting()
                terminal.discardQuestion()
                guard terminal.hasMarkedText() else { return }
                terminal.inputContext?.discardMarkedText()
                terminal.unmarkText()
            }
        }
    }

    static func dismantleNSView(_ terminal: SessionTerminalView, coordinator: Coordinator) {
        terminal.resetInputRouting()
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
