import Darwin
import Foundation

private enum IdentityError: LocalizedError {
    case invalid, size, directory, write, validator, timeout

    var errorDescription: String? {
        switch self {
        case .invalid: return "请粘贴一把完整的 OpenSSH 或 PEM 私钥，包含开头和结尾。"
        case .size: return "私钥文本超过 256 KiB。"
        case .directory: return "无法使用私钥目录。请检查目录属于当前用户、权限为 0700，且路径未使用符号链接。"
        case .write: return "无法安全写入本机私钥文件，请检查目录权限与可用空间。"
        case .validator: return "无法启动本机 SSH 密钥校验。"
        case .timeout: return "本机 SSH 密钥校验超时。"
        }
    }
}

private struct SSHFields {
    var bytes: Data.SubSequence

    mutating func take(_ count: Int) throws -> Data.SubSequence {
        guard bytes.count >= count else { throw IdentityError.invalid }
        let field = bytes.prefix(count)
        bytes = bytes.dropFirst(count)
        return field
    }

    mutating func number() throws -> Int {
        try take(4).reduce(0) { $0 << 8 | Int($1) }
    }

    mutating func field() throws -> Data.SubSequence {
        let length = try number()
        return try take(length)
    }
}

private struct KeyEnvelope {
    let normalized: Data
    let encrypted: Bool

    init(_ text: String) throws {
        guard text.utf8.count <= 256 * 1024 else { throw IdentityError.size }
        let clean = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = clean.split(separator: "\n", omittingEmptySubsequences: false)[...]
        let blank: (Substring) -> Bool = { $0.allSatisfy { $0 == " " || $0 == "\t" } }
        lines = lines.drop(while: blank)
        while let last = lines.last, blank(last) { lines = lines.dropLast() }
        let formats = ["OPENSSH PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY",
                       "DSA PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED PRIVATE KEY"]
        guard let format = formats.first(where: { lines.first == "-----BEGIN " + $0 + "-----" }),
              lines.last == "-----END " + format + "-----" else { throw IdentityError.invalid }
        var body = lines.dropFirst().dropLast()
        var legacyBlockSize: Int?
        if body.first == "Proc-Type: 4,ENCRYPTED" {
            let fields = Array(body.prefix(3))
            guard ["RSA PRIVATE KEY", "EC PRIVATE KEY", "DSA PRIVATE KEY"].contains(format),
                  fields.count == 3, fields[1].hasPrefix("DEK-Info: "), fields[2].isEmpty else { throw IdentityError.invalid }
            let header = fields[1].dropFirst("DEK-Info: ".count).split(separator: ",")
            guard header.count == 2, [16, 32].contains(header[1].utf8.count),
                  header[1].allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw IdentityError.invalid }
            legacyBlockSize = header[1].utf8.count / 2
            body = body.dropFirst(3)
        }
        let encoded = body.joined()
        guard !body.isEmpty, !body.contains(where: { $0.isEmpty }),
              let binary = Data(base64Encoded: encoded), !binary.isEmpty,
              binary.base64EncodedString() == encoded else { throw IdentityError.invalid }
        if format == "OPENSSH PRIVATE KEY" {
            encrypted = try Self.checkOpenSSH(binary)
        } else if let block = legacyBlockSize {
            guard binary.count >= block, binary.count.isMultiple(of: block) else { throw IdentityError.invalid }
            encrypted = true
        } else {
            // PEM wraps a single definite-length DER SEQUENCE. Check the outer
            // length even when the private payload cannot be decrypted here.
            var fields = SSHFields(bytes: binary)
            guard try fields.take(1).first == 0x30, let lead = try fields.take(1).first else { throw IdentityError.invalid }
            var length = Int(lead)
            if length >= 128 {
                let count = length & 127
                guard (1...4).contains(count) else { throw IdentityError.invalid }
                length = try fields.take(count).reduce(0) { $0 << 8 | Int($1) }
            }
            guard length > 0, fields.bytes.count == length else { throw IdentityError.invalid }
            encrypted = format == "ENCRYPTED PRIVATE KEY"
        }
        normalized = Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private static func checkOpenSSH(_ binary: Data) throws -> Bool {
        var fields = SSHFields(bytes: binary)
        let magic = Data("openssh-key-v1\0".utf8)
        guard try fields.take(magic.count) == magic else { throw IdentityError.invalid }
        let cipher = String(decoding: try fields.field(), as: UTF8.self)
        let kdf = String(decoding: try fields.field(), as: UTF8.self)
        var options = SSHFields(bytes: try fields.field())
        guard try fields.number() == 1, try !fields.field().isEmpty else { throw IdentityError.invalid }
        let privateBlock = try fields.field()
        let blockSize = cipher.hasPrefix("aes") ? 16 : 8
        let authenticated = cipher.hasSuffix("-gcm@openssh.com") || cipher == "chacha20-poly1305@openssh.com"
        guard privateBlock.count >= blockSize, privateBlock.count.isMultiple(of: blockSize),
              fields.bytes.count == (authenticated ? 16 : 0) else { throw IdentityError.invalid }
        if cipher == "none" {
            guard kdf == "none", options.bytes.isEmpty else { throw IdentityError.invalid }
            return false
        }
        guard kdf == "bcrypt", try !options.field().isEmpty, try (1...(1 << 20)).contains(options.number()),
              options.bytes.isEmpty else { throw IdentityError.invalid }
        return true
    }
}

final class PastedIdentity: Identifiable {
    let id: UUID
    let url: URL
    private let folderFD, fileFD: Int32
    private let lock = NSLock()
    private var pending = true

    private init(id: UUID, directory: URL, folderFD: Int32, fileFD: Int32) {
        self.id = id
        url = directory.appendingPathComponent(id.uuidString)
        self.folderFD = folderFD
        self.fileFD = fileFD
    }

    static func prepare(_ text: String, inventoryDirectory: URL? = nil) throws -> PastedIdentity {
        let envelope = try KeyEnvelope(text)
        let root: URL
        if let inventoryDirectory {
            guard inventoryDirectory.isFileURL else { throw IdentityError.directory }
            root = inventoryDirectory
        } else if let configured = ProcessInfo.processInfo.environment["RYSSH_HOME"] {
            guard configured.hasPrefix("/") else { throw IdentityError.directory }
            root = URL(fileURLWithPath: configured, isDirectory: true)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ryssh", isDirectory: true)
        }
        let directory = root.appendingPathComponent("identities", isDirectory: true)
        let folderFD = try openFolder(root)
        let id = UUID()
        let fileFD = openat(folderFD, id.uuidString, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fileFD >= 0 else { close(folderFD); throw IdentityError.write }
        let prepared = PastedIdentity(id: id, directory: directory, folderFD: folderFD, fileFD: fileFD)
        do {
            guard fchmod(fileFD, 0o600) == 0 else { throw IdentityError.write }
            try envelope.normalized.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.write(fileFD, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw IdentityError.write }
                    offset += written
                }
            }
            guard fsync(fileFD) == 0 else { throw IdentityError.write }
            try prepared.validate(encrypted: envelope.encrypted)
            var published = stat()
            guard lstat(prepared.url.path, &published) == 0, prepared.owns(published),
                  published.st_nlink == 1 else { throw IdentityError.write }
            return prepared
        } catch {
            prepared.discard()
            throw error
        }
    }

    // Never follow a user-created symlink in any component. Darwin's /var
    // and /tmp are system-provided aliases used by FileManager.temporaryDirectory.
    private static func openFolder(_ root: URL) throws -> Int32 {
        guard root.path.hasPrefix("/"), !root.path.utf8.contains(0) else { throw IdentityError.directory }
        var parts = Array(root.path.split(separator: "/").map(String.init))
        guard !parts.isEmpty, !parts.contains("."), !parts.contains("..") else { throw IdentityError.directory }
        if parts[0] == "var" || parts[0] == "tmp" { parts.insert("private", at: 0) }
        parts.append("identities")
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags)
        guard fd >= 0 else { throw IdentityError.directory }
        do {
            for (index, name) in parts.enumerated() {
                var next = openat(fd, name, flags)
                if next < 0 && errno == ENOENT {
                    guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw IdentityError.directory }
                    next = openat(fd, name, flags)
                }
                guard next >= 0 else { throw IdentityError.directory }
                close(fd)
                fd = next
                if index >= parts.count - 2 {
                    var info = stat()
                    guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
                          (info.st_mode & 0o777) == 0o700 else { throw IdentityError.directory }
                }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func validate(encrypted: Bool) throws {
        var original = stat(), named = stat()
        guard fstat(fileFD, &original) == 0, original.st_nlink == 1,
              lstat(url.path, &named) == 0, owns(named) else { throw IdentityError.write }
        // ssh-keygen opens the input twice for a protected key. /dev/fd/N
        // shares the first read's exhausted file offset. Darwin's volume
        // object path opens this exact inode independently each time.
        let objectPath = "/.vol/\(UInt32(bitPattern: original.st_dev))/\(original.st_ino)"
        let path = stat(objectPath, &named) == 0 && owns(named) ? objectPath : url.path
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-y", "-P", "", "-f", path]
        process.environment = ["LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { throw IdentityError.validator }
        if done.wait(timeout: .now() + 5) == .timedOut {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw IdentityError.timeout
        }
        if process.terminationReason == .exit && process.terminationStatus == 0 { return }
        let diagnosis = (try? errors.fileHandleForReading.read(upToCount: 1024)) ?? Data()
        // For encrypted containers only the framing and the local reader's
        // passphrase challenge can be verified without the owner's passphrase.
        guard encrypted, process.terminationReason == .exit,
              String(decoding: diagnosis, as: UTF8.self).contains("incorrect passphrase supplied to decrypt private key") else {
            throw IdentityError.invalid
        }
    }

    private func owns(_ named: stat) -> Bool {
        var original = stat()
        return fstat(fileFD, &original) == 0 && original.st_dev == named.st_dev &&
            original.st_ino == named.st_ino && (named.st_mode & S_IFMT) == S_IFREG
    }

    private func finish(removing: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard pending else { return }
        pending = false
        if removing {
            var named = stat()
            if fstatat(folderFD, id.uuidString, &named, AT_SYMLINK_NOFOLLOW) == 0, owns(named) {
                unlinkat(folderFD, id.uuidString, 0)
            }
        }
        close(fileFD)
        close(folderFD)
    }

    func retainFile() { finish(removing: false) }
    func discard() { finish(removing: true) }
    deinit { discard() }
}
