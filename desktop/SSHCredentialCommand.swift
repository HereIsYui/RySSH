import Darwin
import Foundation

enum SSHCredentialCommand {
    static func run(_ arguments: [String], vault: AIKeyVault = BatchPasswordStore.vault) -> Int32 {
        guard arguments.count == 2 else { return 1 }
        let operation = arguments[0], account = arguments[1]
        guard account.utf8.count == 64, account.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return 1 }
        do {
            switch operation {
            case "askpass":
                guard let password = try BatchPasswordStore.load(account, vault: vault) else { return 1 }
                try FileHandle.standardOutput.write(contentsOf: password + Data([10]))
            case "save":
                var buffer = [CChar](repeating: 0, count: 8194)
                defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
                let password = buffer.withUnsafeMutableBufferPointer { bytes -> Data? in
                    guard let entry = readpassphrase("SSH 登录密码：", bytes.baseAddress, bytes.count, RPP_REQUIRE_TTY)
                    else { return nil }
                    return Data(bytes: entry, count: strlen(entry))
                }
                guard let password, !password.isEmpty else { return 1 }
                try BatchPasswordStore.store(password, account: account, vault: vault)
            case "save-stdin":
                var data = Data()
                defer { data.resetBytes(in: 0..<data.count) }
                while data.count <= 8192,
                      let chunk = try FileHandle.standardInput.read(upToCount: 8193 - data.count), !chunk.isEmpty {
                    data.append(chunk)
                }
                try BatchPasswordStore.store(data, account: account, vault: vault)
            case "forget":
                try vault.remove(account: account)
            default:
                return 1
            }
            return 0
        } catch {
            return 1
        }
    }
}
