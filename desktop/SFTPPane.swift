import AppKit
import SwiftUI

private extension RemoteEntry {
    var icon: String {
        switch kind {
        case "directory": return "folder.fill"
        case "symlink": return "link"
        default: return "doc"
        }
    }
}

private struct FileTransfer {
    let upload: Bool
    let name: String
    let local: URL
    let directory: String
    var destination: SFTPLocalDestination?
}

private enum FileOperation {
    case list(String)
    case transfer(FileTransfer)
}

@MainActor
struct SFTPPane: View {
    let host: Host
    var onBusyChanged: (Bool) -> Void = { _ in }

    var body: some View {
        RemoteBrowser(host: host, onBusyChanged: onBusyChanged)
            .id(host.name)
    }
}

@MainActor
private struct RemoteBrowser: View {
    @StateObject private var panels = NativePanels()
    @StateObject private var connection: SFTPConnection
    let host: Host
    let onBusyChanged: (Bool) -> Void
    @State private var path: String?
    @State private var entries: [RemoteEntry] = []
    @State private var selection: String?
    @State private var operation: FileOperation?
    @State private var cancelling = false
    @State private var errorMessage: String?
    @State private var retryOperation: FileOperation?
    @State private var notice: String?

    init(host: Host, onBusyChanged: @escaping (Bool) -> Void) {
        self.host = host
        self.onBusyChanged = onBusyChanged
        _connection = StateObject(wrappedValue: SFTPConnection { try Workspace.sftpProcess(for: host.name) })
    }

    private var selectedFile: RemoteEntry? {
        entries.first { $0.id == selection && $0.isFile }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                DeskSectionHeader(title: "SFTP 文件", subtitle: host.name)
                Spacer()
                Button { if let file = selectedFile { chooseDownload(file) } } label: {
                    Label("下载…", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(DeskButtonStyle(primary: false))
                .disabled(operation != nil || selectedFile == nil)
                Button { chooseUpload() } label: {
                    Label("上传…", systemImage: "arrow.up.to.line")
                }
                .buttonStyle(DeskButtonStyle(primary: true))
                .disabled(operation != nil || path == nil)
            }

            VStack(alignment: .leading, spacing: 0) {
                pathBar
                Divider()
                fileTable
                Divider()
                statusBar
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .deskCard()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DeskPalette.canvas)
        .background(NativePanelAnchor(panels: panels))
        .task {
            if path == nil, operation == nil { await run(.list(".")) }
        }
        .onDisappear { connection.close() }
    }

    private var pathBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .font(.system(size: 16))
                .foregroundStyle(DeskPalette.accent)
                .accessibilityHidden(true)
            Text(path ?? "远端登录目录")
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(path ?? "")
            Spacer(minLength: 8)
            Button { if let path { load(parent(of: path)) } } label: {
                Image(systemName: "arrow.up").frame(width: 24, height: 24)
            }
            .help("上一级目录").accessibilityLabel("上一级目录")
            .disabled(operation != nil || path == nil || path == "/")
            Button { load(path ?? ".") } label: {
                Image(systemName: "arrow.clockwise").frame(width: 24, height: 24)
            }
            .help("刷新目录").accessibilityLabel("刷新目录")
            .disabled(operation != nil)
        }
        .buttonStyle(.borderless)
        .tint(DeskPalette.muted)
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
    }

    private var fileTable: some View {
        Table(entries, selection: $selection) {
            TableColumn("名称") { entry in
                HStack(spacing: 10) {
                    Image(systemName: entry.icon)
                        .foregroundStyle(entry.isDirectory ? DeskPalette.accent : DeskPalette.muted)
                        .frame(width: 18)
                    if entry.isDirectory {
                        Button { if let path { load(remotePath(path, entry.name)) } } label: {
                            Text(entry.name).lineLimit(1)
                        }
                        .buttonStyle(.link)
                        .tint(DeskPalette.accent).disabled(operation != nil)
                    } else {
                        Text(entry.name).lineLimit(1)
                    }
                }
                .frame(minHeight: 28)
                .help(entry.kind == "symlink" ? "符号链接 · 请选择实际目录或文件进行操作" : entry.name)
            }
            TableColumn("大小") { entry in
                Text(entry.isFile ? ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file) : "—")
                    .font(.callout.monospacedDigit()).foregroundStyle(DeskPalette.muted)
            }
            .width(min: 52, ideal: 80, max: 110)
            TableColumn("修改时间") { entry in
                Text(Date(timeIntervalSince1970: entry.mtime).formatted(date: .abbreviated, time: .shortened))
                    .font(.callout.monospacedDigit()).foregroundStyle(DeskPalette.muted)
            }
            .width(min: 104, ideal: 152, max: 196)
        }
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 33)
        .overlay {
            if entries.isEmpty, operation == nil, errorMessage == nil, path != nil {
                VStack(spacing: 9) {
                    Image(systemName: "folder").font(.system(size: 25, weight: .light))
                    Text("这个目录是空的").font(.callout)
                }
                .foregroundStyle(DeskPalette.muted)
                .allowsHitTesting(false)
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let operation {
                switch operation {
                case .list:
                    ProgressView().controlSize(.small)
                    Text(notice.map { $0 + " · 正在刷新目录…" } ?? "正在读取目录…")
                case .transfer(let transfer):
                    VStack(alignment: .leading, spacing: 4) {
                        Text((cancelling ? "正在取消 " : (transfer.upload ? "正在上传 " : "正在下载 ")) + transfer.name)
                            .lineLimit(1).truncationMode(.middle).help(transfer.name)
                        if let progress = connection.progress {
                            HStack(spacing: 8) {
                                ProgressView(value: Double(progress.bytes), total: Double(max(1, progress.total)))
                                    .progressViewStyle(.linear).frame(maxWidth: 180)
                                Text(byteCount(progress.bytes) + " / " + byteCount(progress.total))
                                    .font(.caption.monospacedDigit())
                            }
                        } else {
                            Text("正在准备传输…").font(.caption)
                        }
                    }
                }
            } else if let errorMessage {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text(errorMessage).textSelection(.enabled)
            } else if let notice {
                Image(systemName: retryOperation == nil ? "checkmark.circle" : "xmark.circle")
                Text(notice).textSelection(.enabled)
            } else if path != nil {
                Text("\(entries.count) 个项目")
                if let selection {
                    Text("·").accessibilityHidden(true)
                    Text("已选 \(selection)").lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            if case .transfer = operation {
                Button("取消传输") {
                    cancelling = true
                    connection.cancel()
                }
                .buttonStyle(DeskButtonStyle()).disabled(cancelling)
            } else if let retryOperation, operation == nil {
                Button("重试") { retry(retryOperation) }.buttonStyle(.link)
            }
        }
        .font(.callout)
        .foregroundStyle(DeskPalette.muted)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(minHeight: 39)
    }

    private func byteCount(_ bytes: Int64) -> String {
        bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func remotePath(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    private func parent(of directory: String) -> String {
        if directory == "." { return ".." }
        let result = (directory as NSString).deletingLastPathComponent
        return result.isEmpty ? "." : result
    }

    private func read(_ directory: String) async throws {
        let listing = try await connection.list(directory)
        try Task.checkCancellation()
        let items = listing.entries.filter {
            !$0.name.isEmpty && $0.name != "." && $0.name != ".." && !$0.name.contains("/")
        }
        entries = items.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if path != listing.path || !entries.contains(where: { $0.id == selection }) { selection = nil }
        path = listing.path
    }

    private func load(_ directory: String) {
        Task { await run(.list(directory)) }
    }

    private func chooseUpload() {
        guard let directory = path, operation == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "选择要上传的本地文件"
        panel.prompt = "上传"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panels.choose(panel) { local in
            let transfer = FileTransfer(upload: true, name: local.lastPathComponent, local: local, directory: directory)
            Task { await run(.transfer(transfer)) }
        }
    }

    private func chooseDownload(_ entry: RemoteEntry) {
        guard let directory = path, entry.isFile, operation == nil else { return }
        chooseDestination(for: entry.name, directory: directory)
    }

    private func chooseDestination(for name: String, directory: String, previous: URL? = nil) {
        let panel = NSSavePanel()
        panel.title = "下载到本机"
        if let previous {
            panel.directoryURL = previous.deletingLastPathComponent()
            panel.message = "本机目标文件已变化，请重新选择保存位置或确认替换。"
        }
        panel.prompt = "下载"
        panel.nameFieldStringValue = previous?.lastPathComponent ?? name
        panel.canCreateDirectories = true
        panels.save(panel) { local in
            let transfer = FileTransfer(upload: false, name: name, local: local, directory: directory,
                                        destination: SFTPLocalDestination(at: local))
            Task { await run(.transfer(transfer)) }
        }
    }

    private func retry(_ request: FileOperation) {
        if case .transfer(let transfer) = request, !transfer.upload,
           transfer.destination == nil || transfer.destination != SFTPLocalDestination(at: transfer.local) {
            chooseDestination(for: transfer.name, directory: transfer.directory, previous: transfer.local)
            return
        }
        Task { await run(request) }
    }

    private func copy(_ transfer: FileTransfer) async throws {
        onBusyChanged(true)
        defer { onBusyChanged(false) }
        try await connection.transfer(upload: transfer.upload, remote: remotePath(transfer.directory, transfer.name),
                                      local: transfer.local, destination: transfer.destination)
    }

    private func run(_ request: FileOperation) async {
        guard operation == nil else { return }
        operation = request
        notice = nil
        errorMessage = nil
        retryOperation = nil
        cancelling = false
        defer { operation = nil }
        do {
            switch request {
            case .list(let directory):
                try await read(directory)
            case .transfer(let transfer):
                try await copy(transfer)
                if transfer.upload {
                    notice = "已上传 " + transfer.name
                    operation = .list(transfer.directory)
                    do {
                        try await read(transfer.directory)
                        selection = transfer.name
                    } catch {
                        retryOperation = .list(transfer.directory)
                        errorMessage = "已上传 " + transfer.name + "，刷新目录失败。" + error.localizedDescription
                    }
                } else {
                    notice = "已下载到 " + transfer.local.path
                }
            }
        } catch is CancellationError {
            if case .transfer(let transfer) = request {
                notice = "已取消" + (transfer.upload ? "上传 " : "下载 ") + transfer.name
                retryOperation = request
            }
        } catch {
            errorMessage = error.localizedDescription
            retryOperation = request
        }
    }
}
