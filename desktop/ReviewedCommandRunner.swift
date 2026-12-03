import Darwin
import Foundation

struct ReviewedSSHRoute: Decodable, Sendable {
    let arguments: [String]
    let environment: [String: String]
}

private struct ReviewedCommandError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ReviewedCommandRunner {
    // Limit retained text, but continue draining both streams to capture the
    // command's real exit status even when its output is large.
    private static let streamLimit = 16 * 1024

    private struct Capture {
        var first = Data()
        var tail = Data()
        var total = 0

        func text(count: Int? = nil) -> String {
            String(decoding: first.prefix(count ?? first.count), as: UTF8.self)
        }
    }

    private static func read(_ file: FileHandle, lifetime: CommandLifetime, tailSize: Int = 0) async throws -> Capture {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? file.close() }
                do {
                    var data = Capture()
                    var fd = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    while !lifetime.stopped {
                        // A proxy can keep a pipe open after the SSH child exits.
                        let ready = poll(&fd, 1, 200)
                        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                        guard ready > 0 else { throw POSIXError(.EIO) }
                        let n = buffer.withUnsafeMutableBytes { Darwin.read(fd.fd, $0.baseAddress, $0.count) }
                        if n < 0 && errno == EINTR { continue }
                        guard n >= 0 else { throw POSIXError(.EIO) }
                        if n == 0 { break }
                        let part = buffer.prefix(n)
                        data.total += part.count
                        data.first.append(contentsOf: part.prefix(streamLimit - data.first.count))
                        if tailSize > 0 {
                            data.tail.append(contentsOf: part.suffix(tailSize))
                            data.tail = data.tail.suffix(tailSize)
                        }
                    }
                    continuation.resume(returning: data)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func write(_ bytes: Data, into file: FileHandle, lifetime: CommandLifetime) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                // Even if SSH closed stdin early, its exit and stderr carry
                // the transport diagnosis. A completed command has a receipt.
                defer { try? file.close(); continuation.resume() }
                var fd = pollfd(fd: file.fileDescriptor, events: Int16(POLLOUT), revents: 0)
                bytes.withUnsafeBytes { buffer in
                    var offset = 0
                    while offset < buffer.count && !lifetime.stopped {
                        let ready = poll(&fd, 1, 200)
                        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                        guard ready > 0 else { break }
                        let n = Darwin.write(fd.fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                        if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                        guard n > 0 else { break }
                        offset += n
                    }
                }
            }
        }
    }

    static func validate(_ command: String, allowBlank: Bool = false) throws {
        guard allowBlank || !command.trimmingCharacters(in: .whitespaces).isEmpty, command.utf8.count <= 4096,
              !command.unicodeScalars.contains(where: { c in
                  if c.properties.isDefaultIgnorableCodePoint || c.value == 0x2800 { return true }
                  switch c.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return true
                  case .spaceSeparator: return c.value != 0x20
                  default: return false
                  }
              }) else { throw ReviewedCommandError("命令需为单行可见文字，最长 4096 字节。") }
    }

    private static func connectionError(_ diagnostic: String) -> ReviewedCommandError {
        if diagnostic.contains("Permission denied (") || diagnostic.contains("Too many authentication failures") {
            return ReviewedCommandError("SSH 认证失败，请检查登录账号及密钥或密码。")
        }
        if diagnostic.contains("Host key verification failed") || diagnostic.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return ReviewedCommandError("SSH 主机指纹校验失败，请核对主机指纹。")
        }
        if diagnostic.contains("Connection refused") || diagnostic.contains("Could not resolve hostname") {
            return ReviewedCommandError("SSH 无法连接目标主机，请检查地址、端口和网络。")
        }
        return ReviewedCommandError("SSH 连接中断，未收到完整的执行状态。请先核对服务器上的结果。")
    }

    static func run(_ command: String, route: ReviewedSSHRoute, directory: String? = nil,
                    executable: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
                    timeout: Duration = .seconds(30)) async throws -> RemoteCommandResult {
        try validate(command)
        try Task.checkCancellation()
        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = executable
        process.arguments = route.arguments
        process.environment = ProcessInfo.processInfo.environment
            .merging(["LC_ALL": "C"]) { _, next in next }
            .merging(route.environment) { _, next in next }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let writer = input.fileHandleForWriting
        let flags = fcntl(writer.fileDescriptor, F_GETFL)
        guard flags >= 0, fcntl(writer.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        let exit = AsyncStream<Void> { continuation in
            process.terminationHandler = { _ in continuation.finish() }
        }
        let marker = "\nRYSSH-" + UUID().uuidString + "="
        // sh -c receives exactly the reviewed bytes. The reviewed program
        // reads EOF on stdin. Its status, including 255, is distinct from SSH.
        let quoted = command.replacingOccurrences(of: "'", with: "'\\''")
        var prefix = ""
        if let directory {
            guard directory.hasPrefix("/"), directory.utf8.count <= 4096,
                  !directory.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.isDefaultIgnorableCodePoint })
            else { throw ReviewedCommandError("当前目录无效，请重新提问。") }
            prefix = "cd '" + directory.replacingOccurrences(of: "'", with: "'\\''") + "' && "
        }
        let script = prefix + "sh -c '\(quoted)' </dev/null\ncode=$?\nprintf '\(marker)%d\\n' \"$code\" >&2\n"
        try process.run()
        let lifetime = CommandLifetime(process: process)
        let timer = Task {
            do { try await Task.sleep(for: timeout); lifetime.stop(.timedOut) }
            catch { }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            async let stdout = read(output.fileHandleForReading, lifetime: lifetime)
            async let stderr = read(errors.fileHandleForReading, lifetime: lifetime, tailSize: marker.utf8.count + 4)
            async let sent: Void = write(Data(script.utf8), into: writer, lifetime: lifetime)
            let (out, err, _) = try await (stdout, stderr, sent)
            for await _ in exit {}
            let stop = lifetime.finish()
            try Task.checkCancellation()
            if stop == .timedOut {
                throw ReviewedCommandError("命令执行超时，已断开本次连接。请先核对服务器上的结果。")
            }
            let tail = String(decoding: err.tail, as: UTF8.self)
            guard process.terminationReason == .exit, process.terminationStatus == 0,
                  let range = tail.range(of: marker, options: .backwards), tail.hasSuffix("\n"),
                  let code = Int(tail[range.upperBound...].dropLast()), (0...255).contains(code)
            else { throw connectionError(err.text()) }
            let errBytes = err.total - tail[range.lowerBound...].utf8.count
            return RemoteCommandResult(stdout: out.text(), stderr: err.text(count: errBytes), exitCode: code,
                                       truncated: out.total > streamLimit || errBytes > streamLimit)
        } onCancel: { lifetime.stop(.cancelled) }
    }
}

private final class CommandLifetime: @unchecked Sendable {
    enum Stop { case cancelled, timedOut }
    private let process: Process
    private let lock = NSLock()
    private var finished = false
    private var reason: Stop?
    init(process: Process) { self.process = process }

    var stopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return reason != nil
    }

    func stop(_ cause: Stop) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, reason == nil else { return }
        reason = cause
        // Foundation starts Process in its own process group on macOS.
        // A configured jump connection may also own one of the output pipes.
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        if getpgid(pid) == pid { kill(-pid, SIGKILL) }
        else { process.terminate() }
    }

    func finish() -> Stop? {
        lock.lock()
        defer { lock.unlock() }
        finished = true
        return reason
    }
}
