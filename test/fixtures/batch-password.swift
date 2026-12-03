import Foundation

@main
struct BatchFixture {
    static func host(_ name: String, address: String = "demo.invalid") -> Host {
        Host(name: name, alias: nil, hostname: address, username: "batch", identityFile: nil,
             configFile: nil, port: nil, auth: "key", services: [])
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--ssh-credential" {
            let folder = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("fixture-credentials")
            exit(SSHCredentialCommand.run(Array(CommandLine.arguments.dropFirst(2)), vault: AIKeyVault(directory: folder)))
        }
        let fixture = Data("sample fixture".utf8)
        let original = Data("previous fixture".utf8)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = AIKeyVault(directory: folder)
        let first = host("A")
        let addresses = ["FE80::ABCD%en0", "FE80::ABCD%EN0", "2001:DB8::A"]
        let expected = CommandLine.arguments.dropFirst()
        precondition(expected.count == addresses.count)
        for (address, account) in zip(addresses, expected) {
            let swiftAccount = try BatchPasswordStore.account(host("V6", address: address))
            precondition(swiftAccount == account)
        }
        let alias = host("B", address: "DEMO.invalid")
        let blocked = host("已改名")
        let unrelated = host("新主机", address: "other.invalid")
        var configured: [String] = []
        func persist(_ data: Data, _ host: Host) throws -> Bool {
            try BatchPasswordStore.insertIfMissing(data, for: host, vault: vault)
        }
        let result = await BatchPasswordStore.save(password: fixture, hosts: [first, alias, first, blocked], checkTarget: { h, apply in
            if h.name == blocked.name { return "changed" }
            if apply { configured.append(h.name) }
            return apply ? "ready" : "eligible"
        }, persist: persist)
        precondition(result.map(\.status) == [.saved, .preserved, .changed])
        precondition(configured == ["A", "B"])
        let account = try BatchPasswordStore.account(first)
        let saved = try BatchPasswordStore.load(account, vault: vault)
        precondition(saved == fixture)
        let file = folder.appendingPathComponent(account + ".gcm")
        let ciphertext = try Data(contentsOf: file)
        precondition(ciphertext.range(of: fixture) == nil)

        try BatchPasswordStore.replacePassword(original, for: first, vault: vault)
        let retry = try persist(Data(), alias)
        let retained = try BatchPasswordStore.load(account, vault: vault)
        precondition(!retry && retained == original)
        do {
            _ = try persist(Data(), unrelated)
            preconditionFailure("Empty secret must not create an item")
        } catch {}
        let changed = await BatchPasswordStore.save(password: fixture, hosts: [unrelated], checkTarget: { _, apply in
            apply ? "changed" : "eligible"
        }, persist: persist)
        precondition(changed.first?.status == .changed)
        let stopped = await Task {
            await BatchPasswordStore.save(password: Data(), hosts: [first, alias], checkTarget: { _, apply in
                apply ? "ready" : "eligible"
            }, persist: { data, h in
                withUnsafeCurrentTask { $0?.cancel() }
                return try persist(data, h)
            })
        }.value
        precondition(stopped.map(\.name) == ["A"] && stopped.first?.status == .preserved)
        let different = try BatchPasswordStore.account(unrelated)
        precondition(account != different)
        try ciphertext.write(to: folder.appendingPathComponent(different + ".gcm"))
        do {
            _ = try BatchPasswordStore.load(different, vault: vault)
            preconditionFailure("Ciphertext must authenticate its login target")
        } catch {}
        try vault.remove(account: account)
        let removed = try BatchPasswordStore.hasSavedPassword(alias, vault: vault)
        precondition(!removed)
    }
}
