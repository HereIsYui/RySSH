import Foundation
import Security

private func rejects(_ op: () throws -> Void) {
    do { try op(); preconditionFailure("unexpected success") }
    catch { precondition(!error.localizedDescription.contains("fixture-secret")) }
}

@main struct ModelSettingsFixture {
    @MainActor static func main() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let suite = "ryssh.test.model-settings." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = "https://model.example.invalid/tenantA/v1"
        let second = "https://model.example.invalid/tenantB/v1"
        let one = try AIModelConfiguration.endpoint(first), two = try AIModelConfiguration.endpoint(second)
        let vault = AIKeyVault(directory: folder)
        var reads = 0, deletes = 0
        var old: Data? = Data("fixture-secret-old".utf8)
        var denyDelete = true
        let legacy = LegacyAIKey(read: { query in
            precondition(query[kSecAttrAccount as String] as? String == AIKeyVault.account(two))
            precondition(query[kSecAttrService as String] as? String == (Bundle.main.bundleIdentifier ?? "local.ryssh.unbundled") + ".model-api-key")
            reads += 1
            return (old == nil ? errSecItemNotFound : errSecSuccess, old)
        }, remove: { query in
            precondition(query[kSecAttrAccount as String] as? String == AIKeyVault.account(two))
            deletes += 1
            if denyDelete { return errSecAuthFailed }
            old = nil
            return errSecSuccess
        })
        let settings = AIModelSettings(defaults: defaults, vault: vault, legacy: legacy)
        rejects { _ = try settings.apiKey() }
        for invalid in [
            "http://service.example.invalid/v1", "http://localhost.example.invalid/v1", "http://127.1/v1",
            "https://user:pass@example.invalid/v1", "https://example.invalid/v1?", "https://example.invalid/v1#",
            "ftp://127.0.0.1", "//example.invalid/v1", "http://%6cocalhost", "https://example.invalid:/v1",
            "https://example.invalid:65536/v1", "https://example.invalid:999999999999999999999999999/v1",
            "https://example.invalid/v1/%2e%2e/other", "https://example.invalid/a%2fb",
            "https://example.invalid/x%0d%0a", "http://[::ffff:127.0.0.1]/v1"
        ] {
            rejects { try settings.save(baseURL: invalid, model: "m", newKey: "fixture-secret-one") }
        }
        rejects { try settings.save(baseURL: first, model: "\n ", newKey: "fixture-secret-one") }
        rejects { try settings.save(baseURL: first, model: "m", newKey: "fixture-secret\nheader") }
        rejects { try settings.save(baseURL: first, model: "m", newKey: "") }

        precondition(settings.configuration == nil)
        try settings.save(baseURL: " HTTPS://MODEL.EXAMPLE.INVALID:443/tenantA/v1/// ", model: "  model-1  ", newKey: "fixture-secret-one")
        let saved = defaults.dictionary(forKey: "ryssh.aiModel.configuration") as? [String: String]
        precondition(saved == ["baseURL": first, "model": "model-1"])
        let restored = AIModelSettings(defaults: defaults, vault: AIKeyVault(directory: folder), legacy: legacy)
        let restoredKey = try restored.apiKey()
        precondition(restoredKey == "fixture-secret-one" && restored.hasSavedKey(for: first + "/"))
        for other in [second, first.lowercased(), "https://model.example.invalid:444/tenantA/v1"] {
            rejects { try settings.save(baseURL: other, model: "m", newKey: "") }
        }
        let file = folder.appendingPathComponent(AIKeyVault.account(one) + ".gcm")
        let master = folder.appendingPathComponent("master.key")
        for (url, mode) in [(folder, 0o700), (file, 0o600), (master, 0o600)] {
            let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            precondition(permissions == mode)
        }
        let ciphertext = try Data(contentsOf: file)
        precondition(ciphertext.range(of: Data(restoredKey.utf8)) == nil)
        try settings.save(baseURL: first, model: "m", newKey: restoredKey)
        let fresh = try Data(contentsOf: file)
        precondition(fresh != ciphertext)
        precondition(!settings.hasSavedKey(for: second))
        precondition(reads == 0 && deletes == 0)
        rejects { try settings.migrateLegacyKey(for: second) }
        let migrated = try settings.apiKey(for: two)
        precondition(old != nil && migrated == "fixture-secret-old")
        denyDelete = false
        try settings.migrateLegacyKey(for: second)
        precondition(old == nil && reads == 2 && deletes == 2)
        let otherFile = folder.appendingPathComponent(AIKeyVault.account(two) + ".gcm")
        try fresh.write(to: otherFile)
        rejects { _ = try settings.apiKey(for: two) }
        try Data(fresh.dropLast()).write(to: file)
        rejects { _ = try settings.apiKey(for: one) }
        try fm.removeItem(at: master)
        rejects { try settings.save(baseURL: first, model: "failed", newKey: "fixture-secret-bad") }
        precondition(settings.configuration?.model == "m")
        for local in ["http://127.72.0.1:9090/v1", "http://localhost.:80/", "http://[0:0:0:0:0:0:0:1]:3333/v1"] {
            try settings.save(baseURL: local, model: "local", newKey: "")
            let noKey = try settings.apiKey()
            precondition(noKey.isEmpty && AIModelConfiguration.isLoopback(settings.configuration!.baseURL))
        }
        try settings.clear()
        precondition(settings.configuration == nil && defaults.dictionary(forKey: "ryssh.aiModel.configuration") == nil)
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(files == [".lock"] && reads == 2 && deletes == 2)
    }
}
