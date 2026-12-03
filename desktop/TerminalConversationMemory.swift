import Foundation

/// Owned by a single live terminal view. Only completed exchanges are recorded.
struct TerminalConversationMemory {
    private var model: AIModelConfiguration?
    private var recent: [TerminalHistoryTurn] = []

    func turns(for configuration: AIModelConfiguration?) -> [TerminalHistoryTurn] {
        guard configuration != nil, model == configuration else { return [] }
        return recent
    }

    mutating func record(for configuration: AIModelConfiguration?, question: String, answer: String,
                         command: String? = nil, directory: String? = nil,
                         result: RemoteCommandResult? = nil, apiKey: String = "") {
        if model != configuration {
            recent.removeAll()
            model = configuration
        }
        guard configuration != nil else { return }
        recent.append(TerminalHistoryTurn(question: question, answer: answer, command: command,
                                          directory: directory, result: result, apiKey: apiKey))
        if recent.count > 4 { recent.removeFirst() }
    }
}

struct TerminalHistoryTurn: Encodable, Sendable {
    let question, answer: String
    let command, directory: String?
    let result: RemoteCommandResult?

    func redacting(apiKey: String) -> Self {
        guard !apiKey.isEmpty else { return self }
        return Self(question: question, answer: answer, command: command, directory: directory,
                    result: result, apiKey: apiKey)
    }

    fileprivate init(question: String, answer: String, command: String?, directory: String?,
                     result: RemoteCommandResult?, apiKey: String) {
        func clean(_ value: String, limit: Int) -> String {
            RemoteCommandResult.prefixBytes(RemoteCommandResult.modelText(value, apiKey: apiKey), limit: limit)
        }
        self.question = clean(question, limit: 1024)
        self.answer = clean(answer, limit: 2048)
        self.command = command.map { clean($0, limit: 1024) }
        self.directory = directory.map { clean($0, limit: 512) }
        self.result = result?.forModel(apiKey: apiKey, limit: 1536)
    }
}
