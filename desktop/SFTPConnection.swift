import Combine
import Darwin
import Foundation

enum SFTPLocalDestination: Equatable {
    case missing
    case existing(device: dev_t, inode: ino_t, seconds: Int, nanoseconds: Int)

    var fingerprint: String {
        switch self {
        case .missing: return "missing"
        case let .existing(device, inode, seconds, nanoseconds):
            return "\(UInt32(bitPattern: device)):\(inode):\(seconds):\(nanoseconds)"
        }
    }

    init?(at url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { self = .missing; return }
            return nil
        }
        self = .existing(device: info.st_dev, inode: info.st_ino, seconds: info.st_ctimespec.tv_sec,
                         nanoseconds: info.st_ctimespec.tv_nsec)
    }
}

struct RemoteEntry: Decodable, Identifiable {
    let name, kind: String
    let size: Int64
    let mtime: TimeInterval
    var id: String { name }
    var isDirectory: Bool { kind == "directory" }
    var isFile: Bool { kind == "file" }
}

struct RemoteListing {
    let path: String
    let entries: [RemoteEntry]
}

private struct SFTPError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct Request: Encodable {
    let id, action: String
    var remote, local: String?
    var replaceLocal: Bool?
    var expectedLocal: String?
}

private struct Reply: Decodable {
    let path: String?
    let entries: [RemoteEntry]?
    let bytes: Int64?
}

private struct Event: Decodable {
    let id, type: String
    let bytes, total: Int64?
    let result: Reply?
    let message: String?
    let cancelled: Bool?
}

// One CLI process owns the authenticated connection for the lifetime of this file tab.
// Both pipes are drained off the main thread, including large directory listings.
private final class SFTPWorker {
    let events: AsyncThrowingStream<Event, Error>
    private let input: FileHandle

    init(process: Process) throws {
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        input = stdin.fileHandleForWriting
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        let (stream, writer) = AsyncThrowingStream<Event, Error>.makeStream()
        events = stream
        try process.run()

        let output = SFTPOutput(writer: writer)
        output.read(stdout.fileHandleForReading, diagnostics: false)
        output.read(stderr.fileHandleForReading, diagnostics: true)
    }

    func send(_ request: Request) throws {
        var data = try JSONEncoder().encode(request)
        data.append(0x0a)
        try input.write(contentsOf: data)
    }

    func close() { try? input.close() }
    deinit { close() }
}

// Dispatch sources wake only when bytes arrive. Idle server tabs do not occupy
// reader threads. Both sources feed this serial queue to preserve message order.
private final class SFTPOutput {
    private let queue = DispatchQueue(label: "RySSH.SFTP.output", qos: .userInitiated)
    private let writer: AsyncThrowingStream<Event, Error>.Continuation
    private let decoder = JSONDecoder()
    private var line = Data()
    private var diagnostics = Data()
    private var openPipes = 2

    init(writer: AsyncThrowingStream<Event, Error>.Continuation) { self.writer = writer }

    func read(_ handle: FileHandle, diagnostics isDiagnostic: Bool) {
        let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
        source.setEventHandler { [self] in
            let chunk = handle.availableData
            if chunk.isEmpty {
                source.setEventHandler(handler: nil)
                source.cancel()
                openPipes -= 1
                if openPipes == 0 {
                    let detail = String(decoding: diagnostics, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    writer.finish(throwing: SFTPError(message: detail.isEmpty ? "SFTP 连接已关闭，请重试。" : detail))
                }
            } else if isDiagnostic {
                diagnostics.append(chunk)
                if diagnostics.count > 8192 { diagnostics = Data(diagnostics.suffix(8192)) }
            } else {
                var start = chunk.startIndex
                while let end = chunk[start...].firstIndex(of: 0x0a) {
                    line.append(contentsOf: chunk[start..<end])
                    do { writer.yield(try decoder.decode(Event.self, from: line)) }
                    catch { writer.finish(throwing: SFTPError(message: "无法读取 SFTP 会话响应，请重试。")) }
                    line.removeAll(keepingCapacity: false)
                    start = chunk.index(after: end)
                }
                line.append(contentsOf: chunk[start...])
            }
        }
        source.setCancelHandler { try? handle.close() }
        source.resume()
    }
}

@MainActor
final class SFTPConnection: ObservableObject {
    struct Progress {
        let bytes, total: Int64
    }

    private struct Pending {
        let id: String
        let continuation: CheckedContinuation<Reply, Error>
    }

    private let makeProcess: () throws -> Process
    private var worker: SFTPWorker?
    private var pending: Pending?
    @Published private(set) var progress: Progress?

    init(makeProcess: @escaping () throws -> Process) {
        self.makeProcess = makeProcess
    }

    func list(_ remote: String) async throws -> RemoteListing {
        let result = try await perform(action: "list", remote: remote)
        guard let path = result.path, let entries = result.entries else {
            throw SFTPError(message: "SFTP 返回的目录格式有误，请重试。")
        }
        return RemoteListing(path: path, entries: entries)
    }

    func transfer(upload: Bool, remote: String, local: URL, destination: SFTPLocalDestination?) async throws {
        let replace: Bool
        if case .existing = destination { replace = true } else { replace = false }
        let result = try await perform(action: upload ? "upload" : "download", remote: remote,
                                       local: local.path, replaceLocal: replace, expectedLocal: destination?.fingerprint)
        guard result.bytes != nil else { throw SFTPError(message: "无法确认文件传输结果，请刷新目录核对。") }
    }

    func cancel() {
        guard let pending, let worker else { return }
        do { try worker.send(Request(id: pending.id, action: "cancel")) }
        catch { disconnect(error) }
    }

    func close() { disconnect(CancellationError()) }

    private func disconnect(_ error: Error) {
        worker?.close()
        worker = nil
        finish(.failure(error))
    }

    private func finish(_ result: Result<Reply, Error>) {
        let request = pending
        pending = nil
        progress = nil
        request?.continuation.resume(with: result)
    }

    private func start() throws -> SFTPWorker {
        if let worker { return worker }
        let next = try SFTPWorker(process: makeProcess())
        worker = next
        let events = next.events
        Task { [weak self, weak next] in
            do {
                for try await event in events {
                    guard let self, let next, self.worker === next else { return }
                    self.receive(event)
                }
            } catch {
                guard let self, let next, self.worker === next else { return }
                self.disconnect(error)
            }
        }
        return next
    }

    private func receive(_ event: Event) {
        guard let pending, event.id == pending.id else { return }
        switch event.type {
        case "progress":
            if let bytes = event.bytes, let total = event.total, bytes >= 0, total >= bytes {
                progress = Progress(bytes: bytes, total: total)
            }
        case "result":
            if let result = event.result { finish(.success(result)) }
            else { disconnect(SFTPError(message: "SFTP 会话响应缺少结果，请重试。")) }
        case "error":
            if event.cancelled == true { finish(.failure(CancellationError())) }
            else { finish(.failure(SFTPError(message: event.message ?? "SFTP 操作失败。"))) }
        default:
            disconnect(SFTPError(message: "无法识别 SFTP 会话响应，请重试。"))
        }
    }

    private func perform(action: String, remote: String, local: String? = nil, replaceLocal: Bool? = nil,
                         expectedLocal: String? = nil) async throws -> Reply {
        try Task.checkCancellation()
        guard pending == nil else { throw SFTPError(message: "请等待当前 SFTP 操作完成。") }
        let worker = try start()
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = Pending(id: id, continuation: continuation)
                do { try worker.send(Request(id: id, action: action, remote: remote, local: local,
                                             replaceLocal: replaceLocal, expectedLocal: expectedLocal)) }
                catch { disconnect(error) }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                if self?.pending?.id == id { self?.cancel() }
            }
        }
    }
}
