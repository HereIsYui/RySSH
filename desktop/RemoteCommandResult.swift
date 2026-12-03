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

    // Match the credential forms covered by the MCP output filter, including
    // a partial private-key block if the capture ended before its footer.
    static func modelText(_ text: String, apiKey: String) -> String {
        let visible = visibleText(text)
        let scrubbed = visible
            .replacingOccurrences(of: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#,
                                  with: "[已隐藏私钥]", options: .regularExpression)
            .replacingOccurrences(of: #"(?im)(\b(?:(?:proxy-)?authorization|(?:set-)?cookie)["']?[ \t]*[:=][ \t]*)[^\r\n]+"#,
                                  with: "$1[已隐藏]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(["']?\b(?:[a-z0-9]+[_-]){0,6}(?:password|passwd|passphrase|secret(?:[_-]?access[_-]?key)?|api[_-]?key|token)["']?\s*[:=]\s*)(?:"(?:\\.|[^"\\])*(?:"|\z)|'(?:\\.|[^'\\])*(?:'|\z)|[^\s&,;]+)"#,
                                  with: "$1[已隐藏]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(\bBearer[ \t]+)[a-z0-9._~+/=:-]+"#,
                                  with: "$1[已隐藏]", options: .regularExpression)
        return apiKey.isEmpty ? scrubbed : scrubbed.replacingOccurrences(of: apiKey, with: "[已隐藏]")
    }

    func forModel(apiKey: String) -> Self {
        let limit = 12 * 1024
        var clipped = truncated
        func excerpt(_ value: String) -> String {
            let text = Self.modelText(value, apiKey: apiKey)
            let bytes = text.utf8
            guard bytes.count > limit else { return text }
            clipped = true
            var end = bytes.index(bytes.startIndex, offsetBy: limit)
            while bytes[end] & 0xC0 == 0x80 { bytes.formIndex(before: &end) }
            return String(decoding: bytes[..<end], as: UTF8.self)
        }
        let out = excerpt(stdout), err = excerpt(stderr)
        return Self(stdout: out, stderr: err, exitCode: exitCode, truncated: clipped)
    }
}
