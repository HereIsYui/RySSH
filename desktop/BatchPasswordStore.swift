import CryptoKit
import Foundation
import Security

struct BatchPasswordResult: Identifiable {
    enum Status { case saved, preserved, failed, changed }
    let name: String
    let status: Status
    let message: String
    var id: String { name }
    var succeeded: Bool { status == .saved || status == .preserved }
}

private struct PasswordStoreError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum BatchPasswordStore {
    static let vault = AIKeyVault(directory: AIKeyVault.application.directory.deletingLastPathComponent()
        .appendingPathComponent("SSHCredentials", isDirectory: true))

    static func isEligible(_ host: Host) -> Bool {
        (host.auth == "key" || host.auth == "keychain") &&
            host.hostname?.isEmpty == false && host.username?.isEmpty == false &&
            host.alias == nil && host.configFile == nil && host.identityFile == nil && host.keyLabel == nil
    }

    static func account(_ host: Host) throws -> String {
        guard isEligible(host), let user = host.username, let address = host.hostname else {
            throw PasswordStoreError(message: "密码登录需要使用直连地址和明确的 SSH 用户名。")
        }
        // Match the CLI's credential identity, including scoped IPv6 addresses.
        let identity: [Any]
        if let zone = address.firstIndex(of: "%") {
            let scoped = address[..<zone].lowercased() + String(address[zone...])
            identity = ["scoped-ipv6-v2", user, scoped, host.port ?? 22]
        } else {
            identity = [user, address.lowercased(), host.port ?? 22]
        }
        let bytes = try JSONSerialization.data(withJSONObject: identity, options: .withoutEscapingSlashes)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func context(_ account: String) -> String { "RySSH SSH password:" + account }

    static func load(_ account: String, vault: AIKeyVault = vault) throws -> Data? {
        try vault.load(account: account, context: context(account))
    }

    static func hasSavedPassword(_ host: Host, vault: AIKeyVault = vault) throws -> Bool {
        try load(account(host), vault: vault) != nil
    }

    @discardableResult
    static func store(_ password: Data, account: String, replace: Bool = true, vault: AIKeyVault = vault) throws -> Bool {
        guard password.count <= 8192, !password.contains(where: { [0, 10, 13].contains($0) }) else {
            throw PasswordStoreError(message: "SSH 密码过长或包含换行。")
        }
        return try vault.save(password, account: account, context: context(account), replace: replace)
    }

    static func insertIfMissing(_ password: Data, for host: Host, vault: AIKeyVault = vault) throws -> Bool {
        try store(password, account: account(host), replace: false, vault: vault)
    }

    static func replacePassword(_ password: Data, for host: Host, vault: AIKeyVault = vault) throws {
        try store(password, account: account(host), vault: vault)
    }

    // Only the explicit migration action reads the old Keychain entry.
    static func migrate(_ host: Host) throws {
        let account = try account(host)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "RySSH SSH password",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { _, value in value } as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, !data.isEmpty else {
            let message = status == errSecItemNotFound ? "找不到旧密码，可在编辑服务器时重新输入。" : "未能读取旧密码，可在编辑服务器时重新输入。"
            throw PasswordStoreError(message: message)
        }
        try store(data, account: account, replace: false)
        guard try load(account) == data else {
            throw PasswordStoreError(message: "本机已有不同的密码，已保留两个版本。")
        }
        let deleted = SecItemDelete(query as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
            throw PasswordStoreError(message: "密码已在 RySSH 加密保存，旧钥匙串条目仍可稍后清理。")
        }
    }

    @MainActor
    static func save(password: Data, hosts: [Host], workspace: Workspace) async -> [BatchPasswordResult] {
        let results = await save(password: password, hosts: hosts, checkTarget: { host, apply in
            var args = ["host", "password-target", host.name, "--hostname", host.hostname ?? "",
                        "--user", host.username ?? "", "--port", String(host.port ?? 22), "--auth", host.auth]
            if apply { args.append("--apply") }
            return try await workspace.command(args)
        }, persist: { bytes, host in
            try await Task.detached(priority: .userInitiated) {
                try insertIfMissing(bytes, for: host)
            }.value
        })
        if !results.isEmpty { await workspace.reload() }
        return results
    }

    @MainActor
    static func save(password: Data, hosts: [Host],
                     checkTarget: (Host, Bool) async throws -> String,
                     persist: (Data, Host) async throws -> Bool) async -> [BatchPasswordResult] {
        var results: [BatchPasswordResult] = []
        var names = Set<String>()
        for host in hosts {
            if Task.isCancelled { break }
            guard names.insert(host.name).inserted else { continue }
            func result(_ status: BatchPasswordResult.Status, _ message: String) -> BatchPasswordResult {
                BatchPasswordResult(name: host.name, status: status, message: message)
            }
            guard isEligible(host) else {
                results.append(result(.changed, "登录目标或密钥设置已更改，已跳过。"))
                continue
            }
            var persisted = false
            do {
                let state = try await checkTarget(host, false)
                guard state == "eligible" || state == "ready" else {
                    results.append(result(.changed, "主机配置已经变化，请刷新后重试。"))
                    continue
                }
                if Task.isCancelled { break }
                let inserted = try await persist(password, host)
                persisted = true
                // Complete the in-flight item on cancellation, then stop before
                // starting the next. An intervening edit must never be overwritten.
                guard try await checkTarget(host, true) == "ready" else {
                    results.append(result(.changed, "本机密码已保留。主机配置已变化，请刷新后核对。"))
                    continue
                }
                results.append(inserted
                    ? result(.saved, "已加密保存到本机。")
                    : result(.preserved, "已保留此登录目标的已有密码。"))
            } catch {
                let prefix = persisted ? "本机密码已保留。请刷新后重试登录设置。" : ""
                results.append(result(.failed, prefix + error.localizedDescription))
            }
        }
        return results
    }
}
