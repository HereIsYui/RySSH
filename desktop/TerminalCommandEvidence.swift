import Foundation

struct TerminalCommandEvidence {
    let command: String
    let directory: String?
    let exitCode: Int
    let output: String
    let truncated: Bool
}

// Input to receive() comes exclusively from the SSH PTY. Local prompts,
// questions, keyboard events and model answers never pass through this parser.
final class TerminalCommandCapture {
    private let marker: [UInt8]
    private let outputLimit = 8 * 1024
    private enum Escape { case plain, escape, csi, osc, string, stringEscape }
    private var escape = Escape.plain
    private var sequence = [UInt8]()
    private var oversized = false
    private var armed = false
    private var started = false
    private var outputEnded = false
    private var directory: String?
    private var echoed: String?
    private var previousCommand: String?
    private var output = [UInt8]()
    private var clipped = false
    private var diagnostics = TerminalDiagnosticTail()
    private var parseError = ShellParseDiagnostic()
    private(set) var last: TerminalCommandEvidence?
    private(set) var generation = 0

    init(token: String) {
        marker = Array(("783;ryssh-" + token + ":").utf8)
    }

    func submitted(in path: String?, allowCapture: Bool) {
        generation += 1
        let previous = last?.command
        last = nil
        discard()
        previousCommand = previous
        armed = allowCapture
        directory = path
    }

    // Any subsequent foreground input makes the entire command unsuitable,
    // even if the program later echoes a password with a different label.
    func discard() {
        armed = false
        started = false
        outputEnded = false
        directory = nil
        echoed = nil
        previousCommand = nil
        output.removeAll()
        sequence.removeAll()
        escape = .plain
        clipped = false
        diagnostics = TerminalDiagnosticTail()
        parseError = ShellParseDiagnostic()
    }

    func visibleCommand(_ text: String) {
        if armed { echoed = text }
    }

    func receive(_ bytes: ArraySlice<UInt8>) {
        guard armed else { return }
        for byte in bytes {
            guard armed else { return }
            switch escape {
            case .plain:
                if byte == 27 { escape = .escape }
                else if !started, !outputEnded { parseError.append(byte) }
                else if started, !outputEnded, byte >= 32 || [9, 10, 13].contains(byte) {
                    if output.count < outputLimit {
                        output.append(byte)
                    } else {
                        if !clipped {
                            for previous in output { diagnostics.append(previous, collect: false) }
                            clipped = true
                        }
                        diagnostics.append(byte, collect: true)
                    }
                }
            case .escape:
                sequence.removeAll(keepingCapacity: true)
                oversized = false
                switch byte {
                case 91: escape = .csi
                case 93: escape = .osc
                case 80, 88, 94, 95: escape = .string
                default: escape = .plain
                }
            case .csi:
                if (64...126).contains(byte) {
                    if byte == 104, sequence.first == 63,
                       sequence.dropFirst().split(separator: 59).contains(where: {
                           ["47", "1047", "1049"].contains(String(decoding: $0, as: UTF8.self))
                       }) { discard() }
                    escape = .plain
                } else if sequence.count < 64 { sequence.append(byte) }
            case .osc:
                if byte == 7 { handleMarker(); escape = .plain }
                else if byte == 27 { escape = .stringEscape }
                else if sequence.count < 4096 { sequence.append(byte) }
                else { oversized = true }
            case .string:
                if byte == 27 { escape = .stringEscape }
            case .stringEscape:
                // Our shell markers always use BEL. Discard other control
                // strings completely, including hyperlinks and clipboard data.
                escape = byte == 92 ? .plain : .string
            }
        }
    }

    private static let sensitiveCommands = [
        #"(?i)\b(?:sshpass|printenv|keychain|secret-tool|security|pass|env|history)\b"#,
        #"(?i)(?:^|[;&|]\s*)(?:set|export|declare)\s*$"#,
        #"(?i)--?(?:password|passwd|passphrase|api-key|token|secret)(?:[=\s]|$)"#,
        #"(?i)(?:^|[/\s])(?:\.env(?:[.\s]|$)|shadow\b|id_(?:rsa|ed25519|ecdsa)\b|\.(?:netrc|pgpass|bash_history|zsh_history)\b)"#,
        #"(?i)\bkubectl\b[^;&|]*\b(?:get|describe)\s+secrets?\b"#,
        #"(?i)\b(?:mysql|mysqldump)\b[^;&|]*\s-p\S"#,
    ]

    private func handleMarker() {
        guard !oversized, sequence.starts(with: marker) else { return }
        let payload = String(decoding: sequence.dropFirst(marker.count), as: UTF8.self)
        if payload == "start" {
            started = true
            return
        }
        if payload == "output-end" { outputEnded = true; return }
        guard payload.hasPrefix("end:") || payload.hasPrefix("repeat:") else { return }
        defer { discard() }
        let parts = payload.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let code = Int(parts[1]), (0...255).contains(code) else { return }
        let shellError = code == 1 || code == 2 ? parseError.message : nil
        guard started || shellError != nil else { return }
        let command: String
        if parts[0] == "repeat" {
            guard parts[2].isEmpty, let previousCommand, echoed == previousCommand else { return }
            command = previousCommand
        } else {
            guard let data = Data(base64Encoded: String(parts[2])), !data.isEmpty, data.count <= 2048,
                  let text = String(data: data, encoding: .utf8) else { return }
            command = text
        }
        guard
              !command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.isDefaultIgnorableCodePoint }),
              command.first?.isWhitespace == false else { return }
        // Output of credential listing tools is often unlabeled. Never retain
        // those invocations or command-line credential arguments in this scope.
        guard !Self.sensitiveCommands.contains(where: { command.range(of: $0, options: .regularExpression) != nil }) else { return }
        let safeCommand = RemoteCommandResult.modelText(command, apiKey: "")
        guard safeCommand == command else { return }
        diagnostics.finish(collect: clipped)
        let excerpt = shellError ?? (String(decoding: output, as: UTF8.self) + diagnostics.excerpt)
        let text = RemoteCommandResult.modelText(excerpt, apiKey: "")
            .trimmingCharacters(in: .newlines)
        last = TerminalCommandEvidence(command: safeCommand, directory: directory, exitCode: code,
                                       output: text, truncated: clipped)
    }
}

// Bash and zsh reject malformed syntax before firing their execution hooks.
// Match only a shell's own diagnostic at the start of a complete line. Drop
// every other line (including the command echo) as soon as its prefix differs.
private struct ShellParseDiagnostic {
    private static let prefixes = ["bash: ", "-bash: ", "zsh: ", "-zsh: "].map { Array($0.utf8) }
    private var line = [UInt8]()
    private var matchedPrefix = false
    private var skipLine = false
    private(set) var message: String?

    mutating func append(_ byte: UInt8) {
        guard message == nil else { return }
        if byte == 10 || byte == 13 {
            if matchedPrefix, !skipLine {
                let text = String(decoding: line, as: UTF8.self)
                if ["syntax error", "parse error", "语法错误", "語法錯誤"].contains(where: text.contains) { message = text }
            }
            line.removeAll(keepingCapacity: true)
            matchedPrefix = false
            skipLine = false
            return
        }
        guard !skipLine else { return }
        guard line.count < 512, byte >= 32 else { skipLine = true; return }
        line.append(byte)
        if !matchedPrefix {
            if Self.prefixes.contains(line) { matchedPrefix = true }
            else if !Self.prefixes.contains(where: { $0.starts(with: line) }) { skipLine = true }
        }
    }
}

// Keep only complete diagnostic lines after the normal excerpt. Disable the
// extra excerpt for the whole command if the omitted gap could contain part of
// a credential block, a continuation, or a line too long to inspect safely.
private struct TerminalDiagnosticTail {
    private var allowed = true
    private var line = [UInt8]()
    private var recent = [String]()
    private static let privateWords = ["private key", "-----begin", "password", "passwd", "passphrase", "secret",
                                       "token", "api_key", "api-key", "apikey", "cookie", "authorization",
                                       "bearer ", "credential"]
    private static let errors = ["error:", "error[", "fatal:", "failed", "permission denied",
                                 "command not found", "no such file or directory", "错误", "失败"]

    mutating func append(_ byte: UInt8, collect: Bool) {
        guard allowed else { return }
        if byte == 10 || byte == 13 { finish(collect: collect) }
        else if line.count < 2048 { line.append(byte) }
        else { disable() }
    }

    mutating func finish(collect: Bool) {
        guard allowed, !line.isEmpty else { return }
        let text = String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        let lower = text.lowercased()
        if text.hasSuffix("\\") || Self.privateWords.contains(where: lower.contains) {
            disable()
        } else if collect, Self.errors.contains(where: lower.contains) {
            recent.append(text)
            while recent.count > 4 || recent.reduce(0, { $0 + $1.utf8.count }) > 2048 { recent.removeFirst() }
        }
    }

    private mutating func disable() {
        allowed = false
        line.removeAll()
        recent.removeAll()
    }

    var excerpt: String {
        recent.isEmpty ? "" : "\n[… 中间输出已截断，末尾诊断 …]\n" + recent.joined(separator: "\n")
    }
}
