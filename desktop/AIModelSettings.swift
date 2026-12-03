import Combine
import Darwin
import Foundation
import Security

private struct ModelSettingsError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct AIModelConfiguration: Equatable {
    let baseURL: URL
    let model: String

    private static func ipv6(_ host: String) -> String? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }

    static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        if host == "localhost" || host == "localhost." || ipv6(host) == "::1" { return true }
        var address = in_addr()
        return inet_pton(AF_INET, host, &address) == 1 && UInt32(bigEndian: address.s_addr) >> 24 == 127
    }

    static func endpoint(_ text: String) throws -> URL {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = ModelSettingsError(message: "请填写完整的 HTTPS 接口地址。本机服务也可以使用 HTTP。地址可包含 /v1 等路径。")
        guard !value.isEmpty,
              value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !value.contains("\\"),
              let separator = value.range(of: "://"),
              var parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.url?.host(percentEncoded: false), !host.isEmpty else { throw invalid }
        guard parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw ModelSettingsError(message: "接口地址不能包含账号、密码、查询参数或片段。")
        }
        let authority = value[separator.upperBound...].prefix { !"/?#".contains($0) }
        guard !authority.hasSuffix(":") else { throw invalid }
        if parts.rangeOfPort != nil {
            guard let port = parts.port, (1...65535).contains(port) else { throw invalid }
        }

        parts.scheme = scheme
        if host.contains(":") {
            let pieces = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            guard let address = ipv6(String(pieces[0])) else { throw invalid }
            // Interface identifiers on scoped IPv6 addresses are case-sensitive.
            var suffix = ""
            if pieces.count == 2 {
                let zone = pieces[1]
                guard !zone.isEmpty, zone.utf8.allSatisfy({ byte in
                    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95].contains(byte)
                }) else { throw invalid }
                suffix = "%25" + zone
            }
            parts.percentEncodedHost = "[" + address + suffix + "]"
        } else {
            // URL.host(percentEncoded: false) supplies the ASCII IDNA host.
            guard !authority.contains("%"), host.utf8.allSatisfy({ byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95].contains(byte)
            }) else { throw invalid }
            parts.host = host.lowercased()
        }
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        var path = parts.percentEncodedPath
        for component in path.split(separator: "/") {
            guard let decoded = String(component).removingPercentEncoding, decoded != ".", decoded != "..",
                  !decoded.contains("/"), !decoded.contains("\\"),
                  decoded.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
        }
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path
        guard let url = parts.url, scheme == "https" || isLoopback(url) else { throw invalid }
        return url
    }

    fileprivate static func validated(baseURL: String, model: String) throws -> Self {
        let endpoint = try self.endpoint(baseURL)
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ModelSettingsError(message: "请输入模型标识，例如服务提供方列出的模型名称。")
        }
        return Self(baseURL: endpoint, model: name)
    }
}

// Only the explicit migration button accesses the old endpoint-scoped item.
struct LegacyAIKey {
    var read: ([String: Any]) -> (OSStatus, Data?)
    var remove: ([String: Any]) -> OSStatus
    static let system = Self(read: { query in
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }, remove: { SecItemDelete($0 as CFDictionary) })
}

@MainActor
final class AIModelSettings: ObservableObject {
    @Published private(set) var configuration: AIModelConfiguration?
    private let defaults: UserDefaults
    private let vault: AIKeyVault
    private let legacy: LegacyAIKey
    private static let preference = "ryssh.aiModel.configuration"
    private static let scope: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "local.ryssh.unbundled") + ".model-api-key",
        kSecAttrSynchronizable as String: false
    ]

    init(defaults: UserDefaults = .standard, vault: AIKeyVault = .application, legacy: LegacyAIKey = .system) {
        self.defaults = defaults
        self.vault = vault
        self.legacy = legacy
        if let saved = defaults.dictionary(forKey: Self.preference),
           let url = saved["baseURL"] as? String, let model = saved["model"] as? String {
            configuration = try? AIModelConfiguration.validated(baseURL: url, model: model)
        }
    }

    func hasSavedKey(for baseURL: String) -> Bool {
        guard let endpoint = try? AIModelConfiguration.endpoint(baseURL) else { return false }
        return (try? vault.load(endpoint)) != nil
    }

    func migrateLegacyKey(for address: String) throws {
        let endpoint = try AIModelConfiguration.endpoint(address)
        var query = Self.scope
        query[kSecAttrAccount as String] = AIKeyVault.account(endpoint)
        let (status, data) = legacy.read(query.merging([kSecReturnData as String: true]) { _, new in new })
        guard status != errSecItemNotFound else { throw ModelSettingsError(message: "此接口没有旧密钥。可直接输入密钥并保存。") }
        guard status == errSecSuccess, let data, !data.isEmpty, data.count <= 8192,
              data.allSatisfy({ (33...126).contains($0) }) else {
            throw ModelSettingsError(message: "无法读取旧密钥。也可以重新输入一次并保存。")
        }
        if let saved = try vault.load(endpoint), saved != data {
            throw ModelSettingsError(message: "本地已保存另一个密钥。已保留两个版本。")
        }
        try vault.save(data, for: endpoint)
        guard try vault.load(endpoint) == data else { throw ModelSettingsError(message: "本地保存验证失败，旧密钥已保留。") }
        let deleted = legacy.remove(query)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
            throw ModelSettingsError(message: "已完成本地加密保存。旧钥匙串条目仍在，可稍后重试迁移。")
        }
    }

    func save(baseURL: String, model: String, newKey: String) throws {
        let next = try AIModelConfiguration.validated(baseURL: baseURL, model: model)
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            guard key.utf8.count <= 8192, key.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
                throw ModelSettingsError(message: "API Key 中不能包含空格、换行或控制字符。")
            }
            try vault.save(Data(key.utf8), for: next.baseURL)
        } else if !AIModelConfiguration.isLoopback(next.baseURL) {
            guard try vault.load(next.baseURL) != nil else {
                throw ModelSettingsError(message: "这个接口尚未保存 API Key，请输入后再保存。")
            }
        }
        defaults.set(["baseURL": next.baseURL.absoluteString, "model": next.model], forKey: Self.preference)
        configuration = next
    }

    func apiKey() throws -> String {
        guard let endpoint = configuration?.baseURL else {
            throw ModelSettingsError(message: "请先配置模型接口。")
        }
        return try apiKey(for: endpoint)
    }

    func apiKey(for endpoint: URL) throws -> String {
        guard let data = try vault.load(endpoint) else {
            if AIModelConfiguration.isLoopback(endpoint) { return "" }
            throw ModelSettingsError(message: "请在 AI 模型设置中迁移旧密钥，或重新输入一次并保存。")
        }
        return String(decoding: data, as: UTF8.self)
    }

    func clear() throws {
        try vault.clear()
        defaults.removeObject(forKey: Self.preference)
        configuration = nil
    }
}
