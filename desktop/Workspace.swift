import AppKit
import Combine
import Darwin
import Foundation

struct Host: Codable, Identifiable, Hashable {
    let name: String
    var id: String { name }
    let alias, hostname, username, identityFile, configFile: String?
    let port: Int?
    let auth: String
    let services: [String]
    var keyLabel: String? = nil

    // Match verifySessionTarget without putting service names or imported labels in argv.
    fileprivate func expectedTarget() throws -> String {
        let target = Host(name: name, alias: alias, hostname: hostname, username: username,
                          identityFile: identityFile, configFile: configFile, port: port,
                          auth: auth, services: [])
        return String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
    }
}

struct ServerGroup: Codable, Identifiable, Hashable {
    let name: String
    var id: String { name }
    let hosts: [String]
}

private struct WorkspaceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct CLIRuntime: Sendable {
    let node: URL
    let cli: URL

    init(bundle: Bundle = .main) throws {
        guard let resources = bundle.resourceURL else {
            throw WorkspaceError(message: "无法定位 RySSH 的应用资源。")
        }
        func location(key: String, fallback: String) -> URL {
            let value = bundle.object(forInfoDictionaryKey: key) as? String ?? ""
            let path = value.isEmpty ? fallback : value
            return URL(fileURLWithPath: path, relativeTo: resources).standardizedFileURL
        }
        node = location(key: "RySSHNodePath", fallback: "runtime/node")
        cli = location(key: "RySSHCliPath", fallback: "runtime/bin/ryssh.js")
        guard FileManager.default.isExecutableFile(atPath: node.path),
              FileManager.default.isReadableFile(atPath: cli.path) else {
            throw WorkspaceError(message: "找不到应用所需的 Node 或 RySSH 命令程序。请重新安装完整的 RySSH 应用。")
        }
    }

    // Drain both streams concurrently so a full pipe cannot block the CLI.
    private static func read(_ handle: FileHandle) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? handle.close() }
                do {
                    continuation.resume(returning: try handle.readToEnd() ?? Data())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func write(_ data: Data?, to handle: FileHandle?) async throws {
        guard let data, let handle else { return }
        try await Task.detached(priority: .userInitiated) {
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
        }.value
    }

    func run(_ args: [String], script: URL? = nil, input: Data? = nil, cancellable: Bool = false) async throws -> String {
        let process = Process()
        let output = Pipe()
        let diagnostics = Pipe()
        let inputPipe = input.map { _ in Pipe() }
        if let writer = inputPipe?.fileHandleForWriting, fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == -1 {
            throw WorkspaceError(message: "无法建立本机命令输入通道。")
        }
        process.executableURL = node
        process.arguments = [(script ?? cli).path] + args
        if let inputPipe { process.standardInput = inputPipe }
        else { process.standardInput = FileHandle.nullDevice }
        process.standardOutput = output
        process.standardError = diagnostics
        let exit = AsyncStream<Void> { continuation in
            process.terminationHandler = { _ in continuation.finish() }
        }
        if cancellable { try Task.checkCancellation() }
        try await Task.detached(priority: .userInitiated) { try process.run() }.value
        return try await withTaskCancellationHandler {
            async let stdout = Self.read(output.fileHandleForReading)
            async let stderr = Self.read(diagnostics.fileHandleForReading)
            async let written: Void = Self.write(input, to: inputPipe?.fileHandleForWriting)
            let (data, errors) = try await (stdout, stderr)
            // A suspended task may resume on a different thread from process.run().
            // Foundation's termination callback also works across those run loops.
            for await _ in exit {}
            if cancellable { try Task.checkCancellation() }
            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                let message = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw WorkspaceError(message: message.isEmpty ? "RySSH 命令未完成（\(process.terminationStatus)）。" : message)
            }
            try await written
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
            if cancellable, process.isRunning { process.terminate() }
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published var hosts: [Host] = []
    @Published var groups: [ServerGroup] = []
    @Published var errorMessage: String?
    @Published var busy = false

    private var activeOperations = 0
    private var refreshGeneration = 0

    private func withActivity<T>(_ work: () async throws -> T) async rethrows -> T {
        activeOperations += 1
        busy = true
        defer {
            activeOperations -= 1
            busy = activeOperations > 0
        }
        return try await work()
    }

    func command(_ args: [String]) async throws -> String {
        try await withActivity { try await CLIRuntime().run(args) }
    }

    func inspect(_ host: Host, kind: ServerInspection) async throws -> String {
        struct Report: Decodable { let summary: String }
        let args = ["host", "inspect", host.name, "--kind", kind.rawValue,
                    "--expected", try host.expectedTarget()]
        let raw = try await CLIRuntime().run(args, cancellable: true)
        guard let report = try? JSONDecoder().decode(Report.self, from: Data(raw.utf8)),
              !report.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError(message: "未收到有效的状态报告，请重新检查。")
        }
        return report.summary
    }

    func executeReviewed(_ host: Host, command: String, directory: String? = nil) async throws -> RemoteCommandResult {
        struct Request: Encodable { let expected: Host }
        let runtime = try CLIRuntime()
        let worker = runtime.cli.deletingLastPathComponent().appendingPathComponent("desktop-command.js")
        let input = try JSONEncoder().encode(Request(expected: host))
        let raw = try await runtime.run([], script: worker, input: input, cancellable: true)
        guard let route = try? JSONDecoder().decode(ReviewedSSHRoute.self, from: Data(raw.utf8)) else {
            throw WorkspaceError(message: "无法读取这台主机的 SSH 连接配置。")
        }
        return try await ReviewedCommandRunner.run(command, route: route, directory: directory)
    }

    func reload() async {
        do {
            try await withActivity { try await refresh() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func change(_ args: [String], input: Data? = nil) async throws {
        try await withActivity {
            _ = try await CLIRuntime().run(args, input: input)
            do {
                try await refresh()
            } catch {
                errorMessage = "修改已保存，清单刷新失败。\(error.localizedDescription)"
            }
        }
    }

    private func refresh() async throws {
        refreshGeneration += 1
        let generation = refreshGeneration
        do {
            async let hostJSON = command(["host", "list"])
            async let groupJSON = command(["group", "list"])
            let (hostText, groupText) = try await (hostJSON, groupJSON)
            let decoder = JSONDecoder()
            let newHosts = try decoder.decode([Host].self, from: Data(hostText.utf8))
            let newGroups = try decoder.decode([ServerGroup].self, from: Data(groupText.utf8))
            if generation == refreshGeneration {
                hosts = newHosts
                groups = newGroups
            }
        } catch {
            if generation == refreshGeneration { throw error }
        }
    }


    /// Commit only if the CLI still sees the same login targets shown when the files were chosen.
    func applyKeyFiles(_ files: [String: URL], expected hosts: [Host]) async throws -> String {
        var args = ["host", "map-keys"]
        for label in files.keys.sorted() {
            guard let file = files[label] else { continue }
            let mapping = try JSONEncoder().encode([label, file.path])
            args += ["--mapping", String(decoding: mapping, as: UTF8.self)]
        }
        var targets: [[Any]] = []
        for host in hosts {
            guard let label = host.keyLabel, let address = host.hostname else { continue }
            targets.append([label, host.name, address, host.username as Any? ?? NSNull(), host.port ?? 22])
        }
        let snapshot = try JSONSerialization.data(withJSONObject: targets)
        args += ["--targets", String(decoding: snapshot, as: UTF8.self)]
        let json: String
        do { json = try await command(args) }
        catch {
            await reload()
            throw error
        }
        await reload()
        struct Totals: Decodable { let updated, labels: Int }
        guard let counts = try? JSONDecoder().decode(Totals.self, from: Data(json.utf8)) else {
            return "私钥设置已保存，请核对主机清单。"
        }
        return "已应用 \(counts.labels) 个标签，为 \(counts.updated) 台服务器设置了私钥文件。"
    }

    func openTerminal(_ host: Host, verify: Bool = false) throws {
        let invocation = try Self.terminalCommand(host, verify: verify)
        try launchSystemTerminal([invocation.executable] + invocation.arguments)
    }

    static func sftpProcess(for host: Host) throws -> Process {
        let runtime = try CLIRuntime()
        let process = Process()
        process.executableURL = runtime.node
        process.arguments = [runtime.cli.path, "sftp", "session", host.name, "--expected", try host.expectedTarget()]
        return process
    }

    static func terminalCommand(_ host: Host, verify: Bool = false, chineseQueries: Bool = false) throws -> (executable: String, arguments: [String]) {
        let runtime = try CLIRuntime()
        var arguments = [runtime.cli.path, "host", "connect", host.name, "--expected", try host.expectedTarget()]
        if verify { arguments.append("--verify") }
        if chineseQueries { arguments.append("--chinese-queries") }
        return (runtime.node.path, arguments)
    }

    func openPasswordEntry(_ host: Host, panels: NativePanels) async throws {
        guard host.auth == "keychain", host.alias == nil, let user = host.username, let hostname = host.hostname else {
            throw WorkspaceError(message: "密码登录需要使用直连地址和明确的 SSH 用户名。")
        }
        let dialog = NSAlert()
        dialog.messageText = "保存 SSH 密码"
        dialog.informativeText = "为 \(user)@\(hostname) 保存或更新登录密码。"
        dialog.addButton(withTitle: "加密保存")
        dialog.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "SSH 登录密码"
        field.setAccessibilityLabel("SSH 登录密码")
        dialog.accessoryView = field
        dialog.window.initialFirstResponder = field
        defer { field.stringValue = "" }
        guard await panels.response(to: dialog) == .alertFirstButtonReturn, !Task.isCancelled else { return }
        var password = Data(field.stringValue.utf8)
        field.stringValue = ""
        defer { password.resetBytes(in: 0..<password.count) }
        try await Task.detached(priority: .userInitiated) { [password] in
            try BatchPasswordStore.replacePassword(password, for: host)
        }.value
    }

    private func launchSystemTerminal(_ args: [String]) throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw WorkspaceError(message: "找不到 macOS 终端应用。")
        }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("ryssh-\(UUID().uuidString)", isDirectory: true)
        let script = directory.appendingPathComponent("RySSH.command")
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: ownerOnly)
        do {
            // Terminal inherits its own environment. Select the same inventory as the GUI.
            let inventory = ProcessInfo.processInfo.environment["RYSSH_HOME"]
            let setInventory = inventory.map { "export RYSSH_HOME=" + Self.shellArgument($0) } ?? "unset RYSSH_HOME"
            let command = args.map(Self.shellArgument).joined(separator: " ")
            let text = """
            #!/bin/sh
            /bin/rm -f \(Self.shellArgument(script.path))
            /bin/rmdir \(Self.shellArgument(directory.path))
            \(setInventory)
            exec \(command)

            """
            try Data(text.utf8).write(to: script, options: .withoutOverwriting)
            try files.setAttributes(ownerOnly, ofItemAtPath: script.path)
            NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init()) { [weak self] _, error in
                if let error {
                    try? FileManager.default.removeItem(at: directory)
                    Task { @MainActor in self?.errorMessage = error.localizedDescription }
                }
            }
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    private static func shellArgument(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
