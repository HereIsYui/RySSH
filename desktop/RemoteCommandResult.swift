import Foundation

struct RemoteCommandResult: Codable, Sendable {
    let stdout, stderr: String
    let exitCode: Int
    let truncated: Bool

    // Preserve lines and columns, but remove terminal escapes (including
    // hyperlinks and clipboard payloads) from display and model input.
    static func visibleText(_ text: String) -> String {
        let plain = text
            .replacingOccurrences(of: #"(?:\x1B\]|\x{009D})[\s\S]*?(?:\x07|\x1B\\|\x{009C}|\z)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?:\x1B[PX^_]|[\x{0090}\x{0098}\x{009E}\x{009F}])[\s\S]*?(?:\x1B\\|\x{009C}|\z)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?:\x1B\[|\x{009B})[0-?]*[ -/]*(?:[@-~]|\z)|\x1B[ -/]*[@-~]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(plain.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || (!CharacterSet.controlCharacters.contains(scalar)
                && !scalar.properties.isDefaultIgnorableCodePoint)
        })
    }

    // Short switches depend on the program: redis-cli -a is a password,
    // while du -a is an ordinary file listing. Drop the whole matching line
    // since the password can also occur earlier in a pipeline (password-stdin).
    private static let credentialInvocation: NSRegularExpression = {
        let arguments = #"(?=[ \t])[^;&|\r\n]*?[ \t]"#
        let endOption = #"(?=[= \t;&|]|$)"#
        let rules = [
            #"(?:docker|podman)"# + arguments + "login" + arguments + #"(?:-p|--password(?:-stdin)?"# + endOption + ")",
            #"(?:redis-cli|valkey-cli|keydb-cli)"# + arguments + #"(?:-a|--pass"# + endOption + ")",
            #"(?:mysql|mysqldump|mariadb|mariadb-dump|sshpass)"# + arguments + "-p",
            "curl" + arguments + #"(?:-u|-U|--(?:proxy-)?user"# + endOption + ")",
            #"--(?:(?:http-|ftp-|proxy-)?password|passwd|passphrase|api[_-]?key|(?:access[_-]?|bearer[_-]?)?token|client[_-]?secret)"# + endOption
        ]
        return try! NSRegularExpression(pattern: #"(?<![\w.-])(?:"# + rules.joined(separator: "|") + ")")
    }()

    private static func redactingCredentialCommands(_ text: String) -> String {
        guard text.contains("-") else { return text }
        var lines: [String] = []
        var continued: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            continued.append(line)
            if line.hasSuffix("\\") { continue }
            lines.append(redactingInvocation(continued))
            continued.removeAll(keepingCapacity: true)
        }
        if !continued.isEmpty { lines.append(redactingInvocation(continued)) }
        return lines.joined(separator: "\n")
    }

    private static func redactingInvocation(_ lines: [Substring]) -> String {
        let original = lines.joined(separator: "\n")
        guard original.contains("-") else { return original }
        // Examine quoted executable names, switches and escaped continuations
        // as ordinary shell words. Keep the original spelling for other lines.
        var plain = "", quote: Character?, escaped = false
        for char in original.replacingOccurrences(of: "\\\n", with: "") {
            if !escaped {
                if char == quote { quote = nil; continue }
                if quote == nil && (char == "'" || char == "\"") { quote = char; continue }
                if quote != "'" && char == "\\" { escaped = true; continue }
            }
            plain.append((quote != nil || escaped) && ";&|".contains(char) ? "_" : char)
            escaped = false
        }
        let match = credentialInvocation.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain))
        return match == nil ? original : "[已隐藏包含凭据的命令]"
    }

    // Match the credential forms covered by the MCP output filter, including
    // a partial private-key block if the capture ended before its footer.
    static func modelText(_ text: String, apiKey: String) -> String {
        let visible = visibleText(text)
            .replacingOccurrences(of: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#,
                                  with: "[已隐藏私钥]", options: .regularExpression)
        let scrubbed = redactingCredentialCommands(visible)
            .replacingOccurrences(of: #"(?im)(\b(?:(?:proxy-)?authorization|(?:set-)?cookie)["']?[ \t]*[:=][ \t]*)[^\r\n]+"#,
                                  with: "$1[已隐藏]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(["']?\b(?:[a-z0-9]+[_-]){0,6}(?:password|passwd|passphrase|secret(?:[_-]?access[_-]?key)?|api[_-]?key|token)["']?\s*[:=]\s*)(?:"(?:\\.|[^"\\])*(?:"|\z)|'(?:\\.|[^'\\])*(?:'|\z)|[^\s&,;]+)"#,
                                  with: "$1[已隐藏]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(\bBearer[ \t]+)[a-z0-9._~+/=:-]+"#,
                                  with: "$1[已隐藏]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(\b[a-z][a-z0-9+.\-]*://)[^/\s@]+:[^/\s@]+@"#,
                                  with: "$1[已隐藏]@", options: .regularExpression)
            .replacingOccurrences(of: #"(?im)((?:^|[ \t])(?:-u[ \t]*|--(?:proxy-)?user[= \t]+))["']?[^\s:]+:[^\r\n]+"#,
                                  with: "$1[已隐藏]", options: .regularExpression)
            .replacingOccurrences(of: #"\b(?:sk-[A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{16,})"#,
                                  with: "[已隐藏]", options: .regularExpression)
        return apiKey.isEmpty ? scrubbed : scrubbed.replacingOccurrences(of: apiKey, with: "[已隐藏]")
    }

    static func prefixBytes(_ text: String, limit: Int) -> String {
        let bytes = text.utf8
        guard bytes.count > limit else { return text }
        var end = bytes.index(bytes.startIndex, offsetBy: limit)
        while bytes[end] & 0xC0 == 0x80 { bytes.formIndex(before: &end) }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    func forModel(apiKey: String, limit: Int = 12 * 1024) -> Self {
        var clipped = truncated
        func excerpt(_ value: String) -> String {
            let text = Self.modelText(value, apiKey: apiKey)
            guard text.utf8.count > limit else { return text }
            clipped = true
            return Self.prefixBytes(text, limit: limit)
        }
        let out = excerpt(stdout), err = excerpt(stderr)
        return Self(stdout: out, stderr: err, exitCode: exitCode, truncated: clipped)
    }
}
