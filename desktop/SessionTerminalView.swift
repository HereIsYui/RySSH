import AppKit
import SwiftTerm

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
    var onDirectory: ((String) -> Void)?
    private(set) var currentDirectory: String? {
        didSet {
            if let currentDirectory, currentDirectory != oldValue { onDirectory?(currentDirectory) }
        }
    }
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

    enum LineTone: Int {
        case answer = 95, command = 92, action = 96, error = 91
    }

    // Only our own color codes enter SwiftTerm. Never pass through escape
    // sequences from a model, a remote command or a pasted question.
    func writeLocalLine(_ text: String, tone: LineTone? = nil) {
        let visible = RemoteCommandResult.visibleText(text).replacingOccurrences(of: "\n", with: "\r\n")
        let newline = visible.hasSuffix("\r\n") ? "" : "\r\n"
        guard let tone else { feed(text: visible + newline); return }
        let restore: String
        switch getTerminal().currentAttribute.fg {
        case .ansi256(let code): restore = "38;5;\(code)"
        case .trueColor(let r, let g, let b): restore = "38;2;\(r);\(g);\(b)"
        default: restore = "39"
        }
        feed(text: "\u{1b}[\(tone.rawValue)m" + visible + "\u{1b}[\(restore)m" + newline)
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
