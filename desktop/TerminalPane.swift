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
                                 isActive: isActive && ended == nil, ready: hasTerminal, inputTarget: inputTarget,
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
            if ended == nil, let state = inputTarget.questionState {
                Text(state.hint)
            } else if ended == nil && (inputTarget.plain || !queryRequested) {
                Text("普通 SSH · ⌘I 提问")
            }
            if ended != nil {
                Button("重新连接") { reconnect(verify: false) }
                    .buttonStyle(.plain)
            } else {
                Button { inputTarget.terminal?.openQuestionEditor() } label: {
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
        inputTarget.questionState = nil
        inputTarget.plain = false
        verifyNext = verify
        if let queries { chineseQueries = queries }
        attempt += 1
    }
}

enum TerminalQuestionState {
    case editing, editingCommand, waiting, submitted

    var hint: String {
        switch self {
        case .editing: "提问中 · ↩ 预览 · Esc 取消"
        case .editingCommand: "编辑命令 · ↩ 重新预览 · Esc 取消"
        case .waiting: "等待提示符 · ↩ 暂存问题 · ⌥↩ 发送原文"
        case .submitted: "问题已暂存 · 等待提示符 · Esc 取消"
        }
    }
}

@MainActor
private final class TerminalInputTarget: ObservableObject {
    @Published var integrationDetected = false
    @Published var questionState: TerminalQuestionState?
    @Published var plain = false
    weak var terminal: SessionTerminalView?
}

final class SessionTerminalView: LocalProcessTerminalView {
    var isSelected = true
    var readyForQuestions = true
    let promptToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private lazy var manualCapture = TerminalCommandCapture(token: promptToken)
    private weak var submittedPromptLine: BufferLine?
    private var submittedPromptColumn = 0
    private var multilineSubmission = false
    var lastManualCommand: TerminalCommandEvidence? { manualCapture.last }
    var manualCommandGeneration: Int { manualCapture.generation }
    let connectionToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var onConnectionEvent: ((String) -> Void)?
    // Keep only the shape of text typed on the remote line, never its contents.
    // A nil shape means a shell editing key (e.g. history) owns the line.
    private var shellWhitespace: [Bool]? = []
    private var editorReady = false
    private var receivedDirectory = false
    var plainShell = false
    var onPlainShell: (() -> Void)?
    var onQuestionState: ((TerminalQuestionState?) -> Void)?
    private var waitingKeyMonitor: Any?
    private weak var promptStart: BufferLine?
    private weak var promptLine: BufferLine?
    private var promptColumn = 0

    var onIntegrationDetected: (() -> Void)?
    private var detectedIntegration = false
    var onQuestion: ((String, String?) -> Void)?
    private(set) var currentDirectory: String?
    private(set) var conversation: TerminalConversation?
    var conversationMemory = TerminalConversationMemory()
    // A newer manual submission supersedes this result, even if that
    // submission was interactive and cannot be captured.
    var lastReviewed: (generation: Int, model: AIModelConfiguration, outcome: TerminalCommandOutcome)?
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
            manualCapture.receive(queued[...])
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
        let editing = draft != nil || hasMarkedText()
        if editing { draftDisplay.erase(in: getTerminal()) }
        super.dataReceived(slice: slice)
        manualCapture.receive(slice)
        resolvePromptInput()
        if editing {
            if getTerminal().isCurrentBufferAlternate { discardQuestion(); unmarkText() }
            else { redrawDraft() }
        }
    }

    func consumeReviewKey(_ event: NSEvent) -> Bool {
        guard let conversation, isSelected, let window, window.firstResponder === self,
              event.window === window, !event.modifierFlags.contains(.command) else { return false }
        let flags = event.modifierFlags.intersection([.control, .command, .option])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        // Let NSTextInputClient compose, move the caret, paste and repeat keys
        // in the same terminal cells as a question. Only the editor receives them.
        if draft?.commandID != nil {
            if !hasMarkedText(), event.keyCode == 53 || (key == "c" && flags == [.control]) {
                conversation.handle("escape")
                return true
            }
            if flags.contains(.option) {
                // SwiftTerm normally emits ESC then the letter for Option-letter.
                // Keep both parts local, even if ESC would close the editor.
                interpretKeyEvents([event])
                return true
            }
            return false
        }
        guard !event.isARepeat else { return true }
        if event.keyCode == 53 || (key == "c" && flags == [.control]) { conversation.handle("escape") }
        else if flags.isEmpty { conversation.handle(key) }
        return true
    }

    private var blankShellLine: Bool {
        if let shellWhitespace { return shellWhitespace.allSatisfy { $0 } }
        // History and completion can replace the line. Only treat a Chinese
        // commit as a command argument when a visible command precedes it.
        let term = getTerminal(), cursor = term.getCursorLocation()
        guard editorReady, let promptLine else { return true }
        let onPromptRow = promptLine === term.getLine(row: cursor.y)
        let end = onPromptRow ? max(promptColumn, min(cursor.x, promptLine.count)) : promptLine.count
        return promptLine.translateToString(trimRight: true, startCol: promptColumn, endCol: end)
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\0"))).isEmpty
    }

    var atPrompt: Bool {
        isSelected && readyForQuestions && window != nil && process.running && !getTerminal().isCurrentBufferAlternate &&
            editorReady && receivedDirectory && blankShellLine
    }

    private static func startsChineseQuestion(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first(where: {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !$0.properties.isDefaultIgnorableCodePoint
        }) else { return false }
        // An IME may commit the opening quote in a separate event.
        return first.properties.isIdeographic || "“‘「『【（".unicodeScalars.contains(first)
    }

    func routeChinese(_ text: String, pasted: Bool) -> Bool {
        guard isSelected, process.running, onQuestion != nil, !text.isEmpty,
              !plainShell, !getTerminal().isCurrentBufferAlternate,
              Self.startsChineseQuestion(text) else { return false }
        scroll(toPosition: 1)
        guard blankShellLine else { return false }
        guard text.utf8.count <= Self.maxQuestionBytes else {
            editQuestion("", waiting: !atPrompt)
            NSSound.beep()
            return true
        }
        let chunk = pasted ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
        editQuestion(chunk, waiting: !atPrompt)
        return true
    }

    // There is no way to infer whether a foreground process is reading stdin
    // from elapsed time. Only a new prompt can claim a question automatically.
    func resolvePromptInput() {
        guard var line = draft, line.waiting, isSelected, readyForQuestions, process.running, conversation == nil,
              !getTerminal().isCurrentBufferAlternate, atPrompt || plainShell else { return }
        line.waiting = false
        line.directory = currentDirectory
        draft = line
        if line.submitted && !hasMarkedText() { submitDraft(line) }
        else { redrawDraft() }
    }

    func consumePendingShortcut(_ event: NSEvent) -> Bool {
        guard let line = draft, line.waiting, isSelected, event.window === window,
              window?.firstResponder === self, !hasMarkedText() else { return false }
        let flags = event.modifierFlags.intersection([.control, .option, .command, .shift])
        guard flags == [.option], event.keyCode == 36 || event.keyCode == 76 else { return false }
        // Re-check the editor after the key event has reached this session.
        if editorReady || plainShell { resolvePromptInput(); return true }
        guard process.running else { return true }
        discardQuestion()
        forward(Array((line.before + line.after + "\r").utf8)[...])
        return true
    }

    func openQuestionEditor() {
        guard isSelected, process.running, !getTerminal().isCurrentBufferAlternate else { return }
        if draft?.waiting == true {
            draft?.waiting = false
            draft?.submitted = false
            redrawDraft()
        }
        editQuestion("")
    }

    private func draftEdited() {
        if draft?.submitted == true { draft?.submitted = false }
    }

    private func submitDraft(_ line: QuestionDraft) {
        if let id = line.commandID {
            discardQuestion()
            conversation?.reviewEdits(id, command: line.before + line.after)
            return
        }
        let question = (line.before + line.after).trimmingCharacters(in: .whitespacesAndNewlines)
        discardQuestion()
        if !question.isEmpty { onQuestion?(question, line.directory) }
    }

    private struct QuestionDraft {
        var before: String
        var after = ""
        var directory: String?
        var waiting = false
        var submitted = false
        var commandID: UUID?

        var state: TerminalQuestionState {
            if commandID != nil { return .editingCommand }
            return waiting ? (submitted ? .submitted : .waiting) : .editing
        }
    }
    private var draft: QuestionDraft? {
        didSet {
            guard oldValue?.state != draft?.state else { return }
            onQuestionState?(draft?.state)
            if draft?.waiting == true && waitingKeyMonitor == nil {
                waitingKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.consumePendingShortcut(event) == true ? nil : event
                }
            } else if draft?.waiting != true, let waitingKeyMonitor {
                NSEvent.removeMonitor(waitingKeyMonitor)
                self.waitingKeyMonitor = nil
            }
        }
    }
    private let draftDisplay = TerminalDraftDisplay()

    func editCommand(_ command: String, id: UUID) {
        guard isSelected, process.running, conversation != nil else { return }
        draft = QuestionDraft(before: command, commandID: id)
        redrawDraft()
    }

    private var acceptsTextInput: Bool {
        isSelected && (conversation == nil || draft?.commandID != nil)
    }

    func editQuestion(_ initial: String, waiting: Bool = false) {
        guard isSelected, let window, process.running, conversation == nil else { return }
        guard !getTerminal().isCurrentBufferAlternate else { NSSound.beep(); return }
        if draft == nil {
            draft = QuestionDraft(before: Self.draftText(initial), directory: atPrompt ? currentDirectory : nil, waiting: waiting)
            redrawDraft()
        }
        if readyForQuestions, window.firstResponder !== self { window.makeFirstResponder(self) }
    }

    private static let maxQuestionBytes = 8192

    private static func draftText(_ text: String) -> String {
        RemoteCommandResult.visibleText(text).components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "\t", with: " ")
    }

    private func redrawDraft() {
        let terminal = getTerminal()
        draftDisplay.erase(in: terminal)
        let composingAtShell = hasMarkedText() && isSelected && editorReady && receivedDirectory
        guard !terminal.isCurrentBufferAlternate, draft?.waiting != true, draft != nil || composingAtShell else {
            feed(text: "")
            return
        }
        scroll(toPosition: 1)
        let marked = composition.string as NSString
        let selectionEnd = min(marked.length, NSMaxRange(compositionSelection))
        let parts = draftParts(replacing: markedReplacement)
        draftDisplay.paint(in: terminal, before: parts.before,
                           markedBefore: Self.draftText(marked.substring(to: selectionEnd)),
                           markedAfter: Self.draftText(marked.substring(from: selectionEnd)),
                           after: parts.after)
        feed(text: "")
    }

    func discardQuestion() {
        draft = nil
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        draftDisplay.erase(in: getTerminal())
        feed(text: "")
    }

    private func consumeDraftInput(_ data: ArraySlice<UInt8>) -> Bool {
        guard var line = draft else { return false }
        switch Array(data) {
        case [13], [10]:
            guard !hasMarkedText() else { return true }
            if line.waiting {
                draft?.submitted = true
                resolvePromptInput()
            } else { submitDraft(line) }
            return true
        case [27], [3]:
            if line.commandID != nil { conversation?.cancel() }
            else { discardQuestion() }
            return true
        case [8], [127]:
            _ = line.before.popLast()
        case EscapeSequences.cmdDelKey, [4]:
            if !line.after.isEmpty { line.after.removeFirst() }
        case EscapeSequences.moveLeftApp, EscapeSequences.moveLeftNormal, [2]:
            if let char = line.before.popLast() { line.after.insert(char, at: line.after.startIndex) }
        case EscapeSequences.moveRightApp, EscapeSequences.moveRightNormal, [6]:
            if !line.after.isEmpty { line.before.append(line.after.removeFirst()) }
        case EscapeSequences.moveHomeApp, EscapeSequences.moveHomeNormal, [1]:
            line.after = line.before + line.after
            line.before = ""
        case EscapeSequences.moveEndApp, EscapeSequences.moveEndNormal, [5]:
            line.before += line.after
            line.after = ""
        case [21]: line.before = ""
        case [11]: line.after = ""
        default:
            guard let text = String(bytes: data, encoding: .utf8),
                  !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return true }
            insertDraftText(text, replacing: nil)
            return true
        }
        line.submitted = false
        draft = line
        redrawDraft()
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        guard draft != nil || hasMarkedText() else { super.setFrameSize(newSize); return }
        draftDisplay.erase(in: getTerminal())
        super.setFrameSize(newSize)
        redrawDraft()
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
        let commandStart = Array(("ryssh-" + promptToken + ":start").utf8)
        let repeatedCommand = Array(("ryssh-" + promptToken + ":repeat:").utf8)
        getTerminal().registerOscHandler(code: 783) { [weak self] bytes in
            guard let self, bytes.elementsEqual(commandStart) || bytes.starts(with: repeatedCommand),
                  let line = self.submittedPromptLine else { return }
            // Readline has echoed the accepted line before the shell emits this
            // marker. Parser diagnostics may already occupy the following rows.
            let term = self.getTerminal(), row = term.getCursorLocation().y - 1
            if row >= 0, (0...row).contains(where: { term.getLine(row: $0) === line }),
               self.submittedPromptColumn < line.count,
               line.translateToString(trimRight: true, startCol: line.count - 1).isEmpty {
                self.manualCapture.visibleCommand(line.translateToString(trimRight: true,
                    startCol: self.submittedPromptColumn, skipNullCellsFollowingWide: true,
                    characterProvider: term.getCharacter(for:)))
            }
            self.submittedPromptLine = nil
        }
        getTerminal().registerOscHandler(code: 780) { [weak self] bytes in
            guard let self, bytes.elementsEqual(marker) else { return }
            let term = self.getTerminal()
            self.promptStart = term.getLine(row: term.getCursorLocation().y)
        }
        let pathPrefix = "ryssh-" + promptToken + ":"
        getTerminal().registerOscHandler(code: 778) { [weak self] bytes in
            guard let self, bytes.count <= 8192,
                  let text = String(bytes: bytes, encoding: .utf8), text.hasPrefix(pathPrefix) else { return }
            self.currentDirectory = Self.decodeDirectory(text.dropFirst(pathPrefix.count))
            self.receivedDirectory = true
        }
        let editorPrefix = pathPrefix + "edit:"
        getTerminal().registerOscHandler(code: 779) { [weak self] bytes in
            guard let self, bytes.count <= 8192, let text = String(bytes: bytes, encoding: .utf8) else { return }
            if text == pathPrefix + "end" {
                self.leavePrompt()
            } else if text == pathPrefix + "plain" {
                self.leavePrompt()
                self.plainShell = true
                self.onPlainShell?()
            } else if text.hasPrefix(editorPrefix) {
                self.editorReady = true
                self.receivedDirectory = true
                self.currentDirectory = Self.decodeDirectory(text.dropFirst(editorPrefix.count))
                self.noteIntegration()
            }
        }
        getTerminal().registerOscHandler(code: 777) { [weak self] bytes in
            guard let self, bytes.elementsEqual(marker) else { return }
            let terminal = self.getTerminal()
            let cursor = terminal.getCursorLocation()
            // A BufferLine follows the prompt as scrollback advances.
            self.promptLine = terminal.getLine(row: cursor.y)
            self.promptColumn = cursor.x
            self.editorReady = true
            self.noteIntegration()
        }
    }

    // Device-status replies originate in the terminal emulator, not the
    // keyboard. A theme asking for the cursor position must not disarm input.
    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        super.send(source: self, data: data)
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard acceptsTextInput else { return }
        if data.elementsEqual([13]) || data.elementsEqual([10]) {
            if hasMarkedText() || (imeReturnEvent != nil && imeReturnEvent === NSApp.currentEvent) { return }
        }
        if consumeDraftInput(data) { return }
        if let text = String(bytes: data, encoding: .utf8), routeChinese(text, pasted: false) { return }
        forward(data)
    }

    private func leavePrompt() {
        editorReady = false
        receivedDirectory = false
        promptStart = nil
        promptLine = nil
        currentDirectory = nil
    }

    private func forward(_ data: ArraySlice<UInt8>) {
        if !editorReady {
            manualCapture.discard()
        } else {
            if data.dropLast().contains(where: { $0 == 10 || $0 == 13 }) { multilineSubmission = true }
            if let last = data.last, last == 13 || last == 10 {
                if data.count > 1 || shellWhitespace == nil || !blankShellLine {
                    submittedPromptLine = promptLine
                    submittedPromptColumn = promptColumn
                    manualCapture.submitted(in: currentDirectory,
                        allowCapture: !multilineSubmission && receivedDirectory && !getTerminal().isCurrentBufferAlternate)
                }
                multilineSubmission = false
            } else if data.elementsEqual([3]) { multilineSubmission = false }
        }
        if editorReady, promptLine == nil, shellWhitespace?.isEmpty == true {
            // ZLE announces editor state before its theme finishes drawing.
            // Record the final prompt cell before sending the first keystroke.
            let terminal = getTerminal(), cursor = terminal.getCursorLocation()
            promptLine = terminal.getLine(row: cursor.y)
            promptColumn = cursor.x
        }
        if let last = data.last, [3, 10, 13].contains(last) {
            leavePrompt()
            shellWhitespace = []
        } else if data.count == 1, data.first == 8 || data.first == 127 {
            _ = shellWhitespace?.popLast()
        } else if data.elementsEqual([21]) {
            shellWhitespace = []
        } else if !data.elementsEqual(EscapeSequences.bracketedPasteStart) &&
                  !data.elementsEqual(EscapeSequences.bracketedPasteEnd) {
            if let text = String(bytes: data, encoding: .utf8), let length = shellWhitespace?.count,
               length + text.utf8.count <= 8192,
               !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                shellWhitespace?.append(contentsOf: text.map(\.isWhitespace))
            } else { shellWhitespace = nil }
        }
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
    private var composition = NSAttributedString(string: "")
    private var compositionSelection = NSRange(location: 0, length: 0)
    private var markedReplacement: NSRange?
    private weak var imeReturnEvent: NSEvent?

    // NSTextInputClient ranges use UTF-16 offsets and include the marked text
    // currently on screen. Map those offsets to the committed draft.
    private func committedRange(for replacement: NSRange) -> NSRange? {
        guard let draft else { return nil }
        let current = markedReplacement ?? NSRange(location: draft.before.utf16.count, length: 0)
        guard replacement.location != NSNotFound else { return current }
        let markedEnd = current.location + composition.length
        let length = draft.before.utf16.count + draft.after.utf16.count - current.length + composition.length
        guard replacement.location >= 0, replacement.location <= length, replacement.length >= 0,
              replacement.length <= length - replacement.location else { return current }
        let end = NSMaxRange(replacement)
        if replacement.location >= current.location && end <= markedEnd { return current }
        func offset(_ position: Int, upper: Bool) -> Int {
            if position <= current.location { return position }
            if position >= markedEnd { return position - composition.length + current.length }
            return upper ? NSMaxRange(current) : current.location
        }
        let lower = offset(replacement.location, upper: false)
        return NSRange(location: lower, length: offset(end, upper: true) - lower)
    }

    private func draftParts(replacing range: NSRange?) -> (before: String, after: String) {
        guard let draft else { return ("", "") }
        let line = draft.before + draft.after
        guard let range, let span = Range(range, in: line) else { return (draft.before, draft.after) }
        return (String(line[..<span.lowerBound]), String(line[span.upperBound...]))
    }

    override func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard acceptsTextInput else { return }
        let next = (value as? NSAttributedString) ?? NSAttributedString(string: value as? String ?? "")
        guard next.length > 0 else { unmarkText(); return }
        let replacement = committedRange(for: replacementRange)
        let parts = draftParts(replacing: replacement)
        guard parts.before.utf8.count + parts.after.utf8.count + next.string.utf8.count <= Self.maxQuestionBytes else {
            NSSound.beep()
            return
        }
        draftEdited()
        markedReplacement = replacement
        composition = next
        let start = max(0, min(selectedRange.location, composition.length))
        compositionSelection = NSRange(location: start, length: max(0, min(selectedRange.length, composition.length - start)))
        redrawDraft()
    }

    override func hasMarkedText() -> Bool { composition.length > 0 }

    override func markedRange() -> NSRange {
        NSRange(location: hasMarkedText() ? (markedReplacement?.location ?? draft?.before.utf16.count ?? 0) : NSNotFound,
                length: composition.length)
    }

    override func selectedRange() -> NSRange {
        guard draft != nil || hasMarkedText() else { return super.selectedRange() }
        return NSRange(location: (markedReplacement?.location ?? draft?.before.utf16.count ?? 0) + compositionSelection.location,
                       length: compositionSelection.length)
    }

    override func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard draft != nil || hasMarkedText() else { return nil }
        let parts = draftParts(replacing: markedReplacement)
        let string = NSMutableAttributedString(string: parts.before)
        string.append(composition)
        string.append(NSAttributedString(string: parts.after))
        guard range.location >= 0, range.location < string.length, range.length >= 0 else { return nil }
        let part = NSRange(location: range.location, length: min(range.length, string.length - range.location))
        actualRange?.pointee = part
        return string.attributedSubstring(from: part)
    }

    override func unmarkText() {
        guard hasMarkedText() || markedReplacement != nil else { return }
        composition = NSAttributedString(string: "")
        compositionSelection = NSRange(location: 0, length: 0)
        markedReplacement = nil
        redrawDraft()
    }

    private func insertDraftText(_ text: String, replacing range: NSRange?) {
        let parts = draftParts(replacing: range)
        guard parts.before.utf8.count + parts.after.utf8.count + text.utf8.count <= Self.maxQuestionBytes else {
            NSSound.beep()
            return
        }
        let chunk: String
        if draft?.commandID != nil {
            // Reject a multiline paste in full. Rewriting it could produce a
            // different shell command from the text the user intended.
            do { try ReviewedCommandRunner.validate(parts.before + text + parts.after, allowBlank: true) }
            catch { NSSound.beep(); return }
            chunk = text
        } else { chunk = Self.draftText(text) }
        draftEdited()
        draft?.before = parts.before + chunk
        draft?.after = parts.after
        redrawDraft()
    }

    override func insertText(_ value: Any, replacementRange: NSRange) {
        let replacement = committedRange(for: replacementRange)
        if hasMarkedText(), let event = NSApp.currentEvent, event.type == .keyDown, [36, 76].contains(event.keyCode) {
            imeReturnEvent = event
        }
        unmarkText()
        guard acceptsTextInput, let text = (value as? NSAttributedString)?.string ?? (value as? String) else { return }
        if draft != nil {
            insertDraftText(text, replacing: replacement)
        } else if !routeChinese(text, pasted: false) {
            super.insertText(text, replacementRange: replacementRange)
        }
    }

    override func paste(_ sender: Any) {
        guard acceptsTextInput, let text = NSPasteboard.general.string(forType: .string) else { return }
        if draft != nil {
            let replacement = committedRange(for: NSRange(location: NSNotFound, length: 0))
            unmarkText()
            insertDraftText(text, replacing: replacement)
        } else if !routeChinese(text, pasted: true) {
            super.paste(sender)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { discardQuestion(); unmarkText() }
        if isSelected && readyForQuestions { window?.makeFirstResponder(self) }
    }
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
        terminal.nativeBackgroundColor = terminalBackground
        terminal.nativeForegroundColor = NSColor(srgbRed: 0.91, green: 0.92, blue: 0.95, alpha: 1)
        terminal.setAccessibilityLabel("SSH 终端，\(host.name)")
        inputTarget.terminal = terminal
        terminal.onQuestionState = { [weak inputTarget, weak terminal] state in
            guard inputTarget?.terminal === terminal else { return }
            inputTarget?.questionState = state
        }
        terminal.onPlainShell = { [weak inputTarget, weak terminal] in
            guard inputTarget?.terminal === terminal else { return }
            inputTarget?.plain = true
        }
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
