import AppKit
import SwiftUI

private struct ImportRow: Decodable, Identifiable {
    let id = UUID()
    let name, status, login: String
    let groups: [String]
    let keyLabel, auth: String?

    enum CodingKeys: String, CodingKey { case name, status, login, groups, keyLabel, auth }

    var canImport: Bool { status == "new" || status == "existing" }
    var authentication: String {
        if auth == "unspecified" { return keyLabel.map { "待确认 · " + $0 } ?? "待确认" }
        if let keyLabel { return keyLabel }
        if auth == "keychain" { return "账号密码" }
        return auth == "key" ? "密钥" : "—"
    }
    var statusLabel: String {
        switch status {
        case "new": return "新增"
        case "existing": return "已有"
        case "conflict": return "重名冲突"
        default: return "跳过"
        }
    }
}

private struct ImportReport: Decodable {
    let snapshot: String
    let hosts: [ImportRow]
    let groups, warnings: [String]
    let keyLabels: [String]?
    let usedIdentityFiles: [String]?

    var importableGroups: [String] {
        let eligible = Set(hosts.filter(\.canImport).flatMap(\.groups))
        return groups.filter(eligible.contains)
    }

    var summary: String {
        let new = hosts.filter { $0.status == "new" }.count
        let existing = hosts.filter { $0.status == "existing" }.count
        return "新增 \(new) · 已有 \(existing) · 跳过 \(hosts.count - new - existing)"
    }
}

private enum ImportStep { case source, preview, finished }

private enum ImportSource { case window, file, paste }

private struct PasteTarget: Identifiable {
    let id: String
}

private struct ImportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Only capture() and paste() construct these files. User-chosen files are never owned.
private final class TemporaryImportCSV {
    let file: URL
    private let directory: URL
    private var removed = false

    init(captured file: URL) throws {
        let directory = file.deletingLastPathComponent().resolvingSymlinksInPath()
        let prefix = "ryssh-termius-"
        let temporaryRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard directory.deletingLastPathComponent().standardizedFileURL.path == temporaryRoot.standardizedFileURL.path,
              directory.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(directory.lastPathComponent.dropFirst(prefix.count))) != nil,
              file.lastPathComponent == "hosts.csv" else {
            throw ImportFailure(message: "临时清单位置无效，请重新选择来源。")
        }
        self.file = file
        self.directory = directory
    }

    static func paste(_ text: String) throws -> TemporaryImportCSV {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportFailure(message: "请先粘贴服务器清单。")
        }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("ryssh-termius-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let csv = try TemporaryImportCSV(captured: directory.appendingPathComponent("hosts.csv"))
            guard manager.createFile(atPath: csv.file.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw ImportFailure(message: "无法创建本机临时清单。")
            }
            return csv
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    func remove() {
        guard !removed else { return }
        do {
            try FileManager.default.removeItem(at: directory)
            removed = true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            removed = true
        } catch {
            // A later release can retry if the directory is still in use.
        }
    }

    deinit { remove() }
}

@MainActor
struct TermiusImportPane: View {
    @StateObject private var panels = NativePanels()
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    @State private var step = ImportStep.source
    @State private var source = ImportSource.window
    @State private var file: URL?
    @State private var activeFile: URL?
    @State private var ownedFile: TemporaryImportCSV?
    @State private var pastedCSV = ""
    @State private var captureWarnings: [String] = []
    @State private var identities: [String: String] = [:]
    @State private var reviewedIdentities: [String: String]?
    @State private var pasteTarget: PasteTarget?
    // Keep a file alive while any label still references it.
    @State private var stagedIdentities: [String: PastedIdentity] = [:]
    @State private var fallbackGroup = "Termius 导入"
    @State private var report: ImportReport?
    @State private var busy: String?
    @State private var committing = false
    @State private var errorMessage: String?
    @State private var showWarnings = false
    @State private var showMappings = true

    private var sourceReady: Bool {
        switch source {
        case .window: return true
        case .file: return file != nil
        case .paste: return !pastedCSV.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var sourceName: String {
        switch source {
        case .window: return "Termius 窗口"
        case .file: return file?.lastPathComponent ?? "文件"
        case .paste: return "粘贴的清单"
        }
    }

    private var title: String {
        switch step {
        case .source: return "从 Termius 导入"
        case .preview: return "预览服务器"
        case .finished: return "导入完成"
        }
    }

    private var stepNumber: Int {
        switch step {
        case .source: return 1
        case .preview: return 2
        case .finished: return 3
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                DeskSectionHeader(title: title)
                Spacer()
                Text("第 \(stepNumber) 步，共 3 步").font(.callout).foregroundStyle(DeskPalette.muted)
            }
            .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 18)
            Group {
                switch step {
                case .source: sourceForm
                case .preview:
                    if let report { preview(report) }
                case .finished:
                    if let report { completion(report) }
                }
            }
            .disabled(busy != nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: 8) {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red).font(.callout).textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    if let busy {
                        ProgressView().controlSize(.small)
                        Text(busy).font(.callout).foregroundStyle(DeskPalette.muted)
                    }
                    Spacer()
                    actions
                }
                .disabled(busy != nil)
            }
            .padding(.horizontal, 24).padding(.vertical, 13)
            .background(DeskPalette.panel)
            .overlay(alignment: .top) { Rectangle().fill(DeskPalette.line).frame(height: 1) }
        }
        .frame(width: 700, height: 550)
        .background(DeskPalette.canvas)
        .background(NativePanelAnchor(panels: panels))
        .tint(DeskPalette.accent).interactiveDismissDisabled(busy != nil)
        .onDisappear { cleanUpOnClose() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            cleanUpOnClose()
        }
        .sheet(item: $pasteTarget) { target in
            PasteIdentitySheet(target: "密钥标签「" + target.id + "」") { prepared in
                stagedIdentities[prepared.url.path] = prepared
                setIdentity(prepared.url.path, for: target.id)
            }
        }
    }

    private var sourceForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("清单来源").font(.headline)
                    VStack(alignment: .leading, spacing: 15) {
                        Picker("清单来源", selection: Binding(get: { source }, set: { selectSource($0) })) {
                            Text("Termius 窗口").tag(ImportSource.window)
                            Text("本地文件").tag(ImportSource.file)
                            Text("粘贴清单").tag(ImportSource.paste)
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        switch source {
                        case .window:
                            sourceDescription("macwindow", "读取 Termius 的 Hosts 页面", "在 Termius 中打开 Hosts 页面，然后点击「读取预览」。")
                        case .file:
                            HStack(spacing: 12) {
                                sourceDescription("doc", file?.lastPathComponent ?? "尚未选择清单", "支持 Termius CSV 和 OpenSSH 配置文件。")
                                    .help(file?.path ?? "")
                                Spacer()
                                Button("选择文件…") { chooseFile() }.buttonStyle(DeskButtonStyle(primary: false))
                            }
                        case .paste:
                            Text("粘贴 CSV 表头和数据行，如 Label,Address,Username,Port,Group。")
                                .font(.callout).foregroundStyle(DeskPalette.muted)
                            TextEditor(text: $pastedCSV)
                                .font(.system(.body, design: .monospaced))
                                .autocorrectionDisabled().scrollContentBackground(.hidden)
                                .padding(5).frame(height: 100)
                                .background(DeskPalette.canvas, in: RoundedRectangle(cornerRadius: 6))
                                .accessibilityLabel("粘贴的 CSV 清单")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16).deskCard()
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("默认分组").font(.headline)
                    LabeledContent("未分组的服务器放入") {
                        TextField("分组名称", text: $fallbackGroup, prompt: Text("Termius 导入"))
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16).deskCard()
                }
                Text("下一步可核对登录方式，并按密钥标签匹配本机私钥。密码可在导入后加密保存在本机。")
                    .font(.callout).foregroundStyle(DeskPalette.muted)
            }
            .padding(.horizontal, 24).padding(.bottom, 18)
        }
    }

    private func sourceDescription(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .center, spacing: 11) {
            Image(systemName: icon).foregroundStyle(DeskPalette.accent)
                .font(.system(size: 17)).frame(width: 36, height: 36)
                .background(DeskPalette.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.callout).foregroundStyle(DeskPalette.muted)
            }
        }
    }

    private func preview(_ plan: ImportReport) -> some View {
        let warnings = captureWarnings + plan.warnings
        let labels = Set(plan.keyLabels ?? []).union(identities.keys).sorted()
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(sourceName).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(plan.summary)
                    .foregroundStyle(DeskPalette.muted)
            }
            .font(.callout)
            if plan.hosts.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass").font(.title).foregroundStyle(DeskPalette.muted)
                    Text("没有识别到服务器")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(plan.hosts) {
                    TableColumn("主机") { Text($0.name).lineLimit(1).help($0.name) }
                    TableColumn("分组") { row in
                        let groups = row.groups.joined(separator: "、")
                        Text(groups).lineLimit(1).help(groups)
                    }
                    TableColumn("登录") { Text($0.login).lineLimit(1).help($0.login) }
                    TableColumn("认证 / 密钥标签") { Text($0.authentication).lineLimit(1).help($0.authentication) }
                    TableColumn("处理方式") { row in
                        Text(row.statusLabel).foregroundStyle(row.canImport ? .primary : .secondary)
                    }
                    .width(76)
                }
                .scrollContentBackground(.hidden)
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .deskCard()
            }
            if !labels.isEmpty {
                DisclosureGroup("匹配本机私钥（\(labels.count) 个标签）", isExpanded: $showMappings) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(labels, id: \.self) { label in
                                HStack {
                                    Text(label).lineLimit(1).help(label)
                                    Spacer()
                                    if let path = identities[label] {
                                        Text(stagedIdentities[path] == nil ? (path as NSString).lastPathComponent : "已粘贴")
                                            .lineLimit(1).foregroundStyle(DeskPalette.muted).help(path)
                                        Button("清除") { setIdentity(nil, for: label) }
                                    }
                                    Button("选择私钥…") { chooseIdentity(for: label) }
                                    Button("粘贴私钥…") { pasteTarget = PasteTarget(id: label) }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 72)
                }
                .font(.callout)
            }
            if !warnings.isEmpty {
                DisclosureGroup("导入提示（\(warnings.count)）", isExpanded: $showWarnings) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                                Text(warning).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 75)
                }
                .font(.callout)
            }
            Text("已有主机会保留原连接资料并加入相应分组。重名冲突和不支持的条目将跳过。")
                .font(.callout).foregroundStyle(DeskPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24).padding(.bottom, 15)
    }

    private func completion(_ imported: ImportReport) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(imported.summary, systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(DeskPalette.accent)
                if !imported.importableGroups.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("已导入的分组").font(.headline)
                        ForEach(imported.importableGroups, id: \.self) { group in
                            Label(group, systemImage: "folder").textSelection(.enabled)
                        }
                    }
                }
                Text("可返回服务器清单查看分组，或到「设置 → 批量配置登录」补齐密码和私钥。")
                    .font(.callout).foregroundStyle(DeskPalette.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18).deskCard()
            .padding(.horizontal, 24).padding(.bottom, 18)
        }
    }

    @ViewBuilder private var actions: some View {
        switch step {
        case .source:
            Button("取消") { dismiss() }.buttonStyle(DeskButtonStyle(primary: false)).keyboardShortcut(.cancelAction)
            Button("读取预览") { Task { await loadPreview(reuseFile: false) } }
                .disabled(!sourceReady).buttonStyle(DeskButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
        case .preview:
            Button("返回") { resetSource(); step = .source }.buttonStyle(DeskButtonStyle(primary: false)).keyboardShortcut(.cancelAction)
            if identities != reviewedIdentities {
                Button("更新预览") { Task { await loadPreview(reuseFile: true) } }.buttonStyle(DeskButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
            } else {
                Button("确认导入") { Task { await commit() } }
                    .disabled(report?.hosts.contains(where: \.canImport) != true).buttonStyle(DeskButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
            }
        case .finished:
            Button("完成") { dismiss() }.buttonStyle(DeskButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "选择 Termius CSV 或 OpenSSH 配置"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panels.choose(panel) { url in
            if url != file { resetSource() }
            file = url
            errorMessage = nil
        }
    }

    private func chooseIdentity(for label: String) {
        let panel = NSOpenPanel()
        panel.title = "选择「" + label + "」使用的本机私钥"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panels.choose(panel) { url in
            setIdentity(url.path, for: label)
        }
    }

    private func setIdentity(_ path: String?, for label: String) {
        identities[label] = path
        let inUse = Set(identities.values)
        for old in stagedIdentities.keys.filter({ !inUse.contains($0) }) {
            stagedIdentities.removeValue(forKey: old)?.discard()
        }
        errorMessage = nil
    }

    private func clearMappings() {
        for identity in stagedIdentities.values { identity.discard() }
        stagedIdentities.removeAll()
        identities.removeAll()
        reviewedIdentities = nil
    }

    private func releaseTemporaryFile() {
        activeFile = nil
        ownedFile?.remove()
        ownedFile = nil
    }

    private func selectSource(_ newValue: ImportSource) {
        guard source != newValue else { return }
        resetSource()
        source = newValue
    }

    private func resetSource() {
        releaseTemporaryFile()
        captureWarnings = []
        clearMappings()
        errorMessage = nil
        report = nil
    }

    private func cleanUpOnClose() {
        // The CLI may already have committed a path while its reply is in flight.
        guard !committing else { return }
        resetSource()
        pastedCSV = ""
    }

    private func arguments(_ verb: String, file: URL) throws -> [String] {
        var args = ["termius", verb, "--file", file.path]
        let group = fallbackGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        if !group.isEmpty { args += ["--group", group] }
        for label in identities.keys.sorted() {
            guard let path = identities[label] else { continue }
            let pair = try JSONEncoder().encode([label, path])
            args += ["--identity-map", String(decoding: pair, as: UTF8.self)]
        }
        return args
    }

    private func prepareFile() async throws -> URL {
        releaseTemporaryFile()
        captureWarnings = []
        switch source {
        case .window:
            let url = try await TermiusWindowReader.capture()
            ownedFile = try TemporaryImportCSV(captured: url)
            captureWarnings = TermiusWindowReader.lastWarnings
            return url
        case .file:
            guard let file else { throw ImportFailure(message: "请选择清单文件。") }
            return file
        case .paste:
            let csv = try TemporaryImportCSV.paste(pastedCSV)
            ownedFile = csv
            return csv.file
        }
    }

    private func loadPreview(reuseFile: Bool) async {
        guard busy == nil else { return }
        busy = source == .window && !reuseFile ? "正在读取 Termius 窗口…" : "正在读取预览…"
        defer { busy = nil }
        errorMessage = nil
        reviewedIdentities = nil
        do {
            let file: URL
            if reuseFile, let activeFile { file = activeFile }
            else {
                clearMappings()
                file = try await prepareFile()
            }
            activeFile = file
            let json = try await workspace.command(arguments("preview", file: file))
            let plan = try JSONDecoder().decode(ImportReport.self, from: Data(json.utf8))
            if !stagedIdentities.isEmpty && plan.usedIdentityFiles == nil {
                throw ImportFailure(message: "当前命令程序无法核对粘贴的密钥文件，请更新 RySSH 后重试。")
            }
            report = plan
            reviewedIdentities = identities
            showWarnings = !plan.warnings.isEmpty || !captureWarnings.isEmpty
            step = .preview
        } catch {
            if !reuseFile { releaseTemporaryFile() }
            errorMessage = "无法读取清单。\(error.localizedDescription)"
        }
    }

    private func commit() async {
        guard let file = activeFile, let plan = report, identities == reviewedIdentities, busy == nil else { return }
        busy = "正在写入清单…"
        committing = true
        defer { busy = nil; committing = false }
        errorMessage = nil
        let pending = stagedIdentities
        do {
            let json = try await workspace.command(arguments("import", file: file) + ["--snapshot", plan.snapshot])
            let result = try? JSONDecoder().decode(ImportReport.self, from: Data(json.utf8))
            let imported = result ?? plan
            if result == nil {
                errorMessage = "清单已写入。结果明细暂时无法读取，可返回服务器清单核对分组。"
            }
            // A successful import checks this exact preview snapshot inside
            // the transaction. Its predicted paths also cover a damaged reply.
            let used = Set(result?.usedIdentityFiles ?? plan.usedIdentityFiles ?? [])
            for (path, identity) in pending {
                if used.contains(path) { identity.retainFile() }
                else { identity.discard() }
            }
            stagedIdentities.removeAll()
            identities.removeAll()
            reviewedIdentities = nil
            report = imported
            releaseTemporaryFile()
            pastedCSV = ""
            step = .finished
            await workspace.reload()
        } catch {
            reviewedIdentities = nil
            errorMessage = "导入未完成。\(error.localizedDescription) 请更新预览后再确认。"
        }
    }

}
