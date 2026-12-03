import CryptoKit
import Darwin
import Foundation

struct AIKeyVault {
    let directory: URL

    static let application = Self(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("RySSH/ModelCredentials", isDirectory: true))

    private func failure(_ text: String) -> NSError {
        NSError(domain: "RySSH.LocalCredentials", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    static func account(_ endpoint: URL) -> String {
        SHA256.hash(data: Data(endpoint.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func item(_ account: String) -> URL {
        directory.appendingPathComponent(account + ".gcm")
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var st = stat()
        guard lstat(directory.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else { throw failure("凭证目录必须仅允许当前用户访问。") }
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        return try body()
    }

    private func write(_ bytes: Data, to url: URL) throws {
        let temporary = directory.appendingPathComponent(".write-" + UUID().uuidString)
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); unlink(temporary.path) }
        try file.write(contentsOf: bytes)
        try file.synchronize()
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(.EIO) }
    }

    private func read(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid(),
              st.st_mode & 0o077 == 0, st.st_size <= 16_384 else { throw failure("凭证文件格式或权限异常。") }
        return try file.readToEnd() ?? Data()
    }

    private func masterKey(create: Bool) throws -> SymmetricKey {
        let file = directory.appendingPathComponent("master.key")
        if let data = try read(file) {
            guard data.count == 32 else { throw failure("本机加密密钥损坏。") }
            return SymmetricKey(data: data)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard create, !files.contains(where: { $0.hasSuffix(".gcm") }) else { throw failure("缺少解密所需的本机密钥。") }
        let key = SymmetricKey(size: .bits256)
        try write(key.withUnsafeBytes { Data($0) }, to: file)
        return key
    }

    func load(_ endpoint: URL) throws -> Data? {
        try load(account: Self.account(endpoint), context: endpoint.absoluteString)
    }

    func load(account: String, context: String) throws -> Data? {
        try locked {
            guard let ciphertext = try read(item(account)) else { return nil }
            let key = try masterKey(create: false)
            do {
                return try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: key,
                                        authenticating: Data(context.utf8))
            } catch { throw failure("本机凭证验证失败，请重新保存。") }
        }
    }

    func save(_ data: Data, for endpoint: URL) throws {
        _ = try save(data, account: Self.account(endpoint), context: endpoint.absoluteString)
    }

    // A batch may reuse a password without replacing an existing record.
    @discardableResult
    func save(_ data: Data, account: String, context: String, replace: Bool = true) throws -> Bool {
        try locked {
            let file = item(account)
            if !replace, let ciphertext = try read(file) {
                // Authenticate before telling the caller that it can reuse this record.
                _ = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: masterKey(create: false),
                                     authenticating: Data(context.utf8))
                return false
            }
            guard !data.isEmpty else { throw failure("此登录目标尚未保存密码，请先输入密码。") }
            let box = try AES.GCM.seal(data, using: masterKey(create: true), authenticating: Data(context.utf8))
            guard let ciphertext = box.combined else { throw failure("本机凭证加密失败。") }
            try write(ciphertext, to: file)
            return true
        }
    }

    func remove(account: String) throws {
        try locked {
            if unlink(item(account).path) != 0 && errno != ENOENT { throw POSIXError(.EACCES) }
        }
    }

    func clear() throws {
        try locked {
            let fm = FileManager.default
            for name in try fm.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".gcm") {
                try fm.removeItem(at: directory.appendingPathComponent(name))
            }
            let key = directory.appendingPathComponent("master.key")
            if unlink(key.path) != 0 && errno != ENOENT { throw POSIXError(.EACCES) }
        }
    }
}
