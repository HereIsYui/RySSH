import AppKit
import SwiftUI

private func clean(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
}

private struct EditorActions: View {
    let error: String?
    let saving: Bool
    let canSave: Bool
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("取消", action: cancel)
                    .buttonStyle(DeskButtonStyle(primary: false))
                    .keyboardShortcut(.cancelAction).disabled(saving)
                Button("保存", action: save)
                    .buttonStyle(DeskButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction).disabled(saving || !canSave)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 13)
        .background(DeskPalette.panel)
        .overlay(alignment: .top) { Rectangle().fill(DeskPalette.line).frame(height: 1) }
    }
}

private struct EditorBlock<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).foregroundStyle(DeskPalette.ink)
            VStack(alignment: .leading, spacing: 11) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(15).deskCard()
        }
    }
}

private enum ConnectionMode: Hashable {
    case directKey, directPassword, alias
}

private struct EditorLabeledStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 10) {
            configuration.label.frame(width: 100, alignment: .leading)
            configuration.content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct HostEditor: View {
    @StateObject private var panels = NativePanels()
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    private let host: Host?

    @State private var name: String
    @State private var mode: ConnectionMode
    @State private var alias: String
    @State private var hostname: String
    @State private var username: String
    @State private var password = ""
    @State private var port: String
    @State private var identityFile: String
    @State private var pastedIdentity: PastedIdentity?
    @State private var showingPaste = false
    @State private var configFile: String
    @State private var services: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(host: Host?) {
        self.host = host
        _name = State(initialValue: host?.name ?? "")
        let mode: ConnectionMode
        if host?.alias != nil {
            mode = .alias
        } else if host?.auth == "keychain" {
            mode = .directPassword
        } else {
            mode = .directKey
        }
        _mode = State(initialValue: mode)
        _alias = State(initialValue: host?.alias ?? "")
        _hostname = State(initialValue: host?.hostname ?? "")
        _username = State(initialValue: host?.username ?? "")
        _port = State(initialValue: host?.port.map(String.init) ?? "")
        _identityFile = State(initialValue: host?.identityFile ?? "")
        _configFile = State(initialValue: host?.configFile ?? "")
        _services = State(initialValue: host?.services.joined(separator: "，") ?? "")
    }

    private var hasRequiredFields: Bool {
        !clean(name).isEmpty && !clean(mode == .alias ? alias : hostname).isEmpty
            && (mode != .directPassword || !clean(username).isEmpty)
    }

    private var previousPasswordTargetChanged: Bool {
        guard let host, host.auth == "keychain" else { return false }
        let newPort = clean(port).isEmpty ? 22 : Int(clean(port))
        return mode != .directPassword
            || clean(hostname).lowercased() != host.hostname?.lowercased()
            || clean(username) != host.username || newPort != (host.port ?? 22)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeskSectionHeader(title: host == nil ? "添加服务器" : "编辑服务器")
                .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    EditorBlock(title: "连接") {
                        if let host {
                            LabeledContent("名称", value: host.name)
                        } else {
                            editorField("名称", $name, "例如 商城测试机")
                        }
                        LabeledContent("登录方式") {
                            Picker("登录方式", selection: $mode) {
                                Text("直连密钥").tag(ConnectionMode.directKey)
                                Text("账号密码").tag(ConnectionMode.directPassword)
                                Text("SSH 别名").tag(ConnectionMode.alias)
                            }
                            .pickerStyle(.segmented).labelsHidden()
                        }
                        if mode == .alias {
                            editorField("SSH 别名", $alias, "例如 web-dev")
                            fileField("SSH 配置文件", path: $configFile, prompt: "使用默认 SSH 配置")
                        } else {
                            editorField("主机地址", $hostname, "IP 地址或域名")
                        }
                    }
                    EditorBlock(title: "身份验证") {
                        editorField("登录用户", $username, mode == .directPassword ? "必填" : "使用 SSH 默认值")
                        editorField("端口", $port, mode == .alias ? "使用 SSH 配置" : "22")
                        if mode != .directPassword {
                            if let label = host?.keyLabel { LabeledContent("密钥标签", value: label) }
                            identityField
                        } else {
                            LabeledContent("登录密码") {
                                SecureField("登录密码", text: $password, prompt: Text("留空可在连接时输入")).labelsHidden()
                            }
                            Text("输入的密码会在这台 Mac 上加密保存。")
                                .font(.callout).foregroundStyle(DeskPalette.muted)
                        }
                        if previousPasswordTargetChanged {
                            Label("密码按账号、地址和端口分别保存。更改登录目标后，可输入新目标的密码。", systemImage: "info.circle")
                                .font(.callout).foregroundStyle(DeskPalette.muted)
                        }
                    }
                    EditorBlock(title: "允许 AI 查询的服务") {
                        TextField("服务名称", text: $services, prompt: Text("nginx.service，api.service"), axis: .vertical)
                            .labelsHidden().lineLimit(1...4)
                        Text("多个 systemd 服务用逗号或换行分隔。留空仍可查看磁盘用量。")
                            .font(.callout).foregroundStyle(DeskPalette.muted)
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 20)
            }
            .labeledContentStyle(EditorLabeledStyle()).textFieldStyle(.roundedBorder).disabled(saving)
            EditorActions(error: errorMessage, saving: saving, canSave: hasRequiredFields,
                          cancel: { discardPastedIdentity(); dismiss() }, save: { Task { await save() } })
        }
        .frame(width: 566, height: 590)
        .background(DeskPalette.canvas)
        .background(NativePanelAnchor(panels: panels))
        .tint(DeskPalette.accent).interactiveDismissDisabled(saving)
        .onChange(of: mode) { _, next in
            discardPastedIdentity()
            if next != .directPassword { password = "" }
        }
        .onDisappear { if !saving { discardPastedIdentity() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            if !saving { discardPastedIdentity() }
        }
        .sheet(isPresented: $showingPaste) {
            PasteIdentitySheet(target: clean(name).isEmpty ? "新服务器" : clean(name)) { prepared in
                discardPastedIdentity()
                pastedIdentity = prepared
                errorMessage = nil
            }
        }
    }

    private var identityField: some View {
        LabeledContent("私钥文件") {
            VStack(alignment: .leading, spacing: 7) {
                if pastedIdentity != nil {
                    HStack(spacing: 8) {
                        Label("已准备粘贴的私钥", systemImage: "key")
                        Button("撤销") { discardPastedIdentity() }.buttonStyle(.link)
                    }
                } else {
                    TextField("私钥文件路径", text: Binding(get: { identityFile }, set: { value in
                        if value.contains(where: { $0.isNewline }) || value.contains("PRIVATE KEY-----") || value.hasPrefix("PuTTY-User-Key-File-") {
                            errorMessage = "这里填写本机文件路径。粘贴密钥请使用「粘贴私钥…」。"
                        } else {
                            identityFile = value
                        }
                    }), prompt: Text("使用默认密钥或 ssh-agent")).labelsHidden()
                }
                HStack(spacing: 8) {
                    Button("选择文件…") {
                        chooseFile("私钥文件") { url in
                            if pastedIdentity?.url.standardizedFileURL == url.standardizedFileURL { return }
                            discardPastedIdentity()
                            identityFile = url.path
                            errorMessage = nil
                        }
                    }
                    Button("粘贴私钥…") { showingPaste = true }
                }
                .controlSize(.small)
            }
        }
    }

    private func discardPastedIdentity() {
        pastedIdentity?.discard()
        pastedIdentity = nil
    }

    private func editorField(_ title: String, _ value: Binding<String>, _ prompt: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: value, prompt: Text(prompt)).labelsHidden()
        }
    }

    private func fileField(_ label: String, path: Binding<String>, prompt: String) -> some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                TextField(label, text: path, prompt: Text(prompt))
                    .labelsHidden()
                Button("选择…") {
                    chooseFile(label) { url in path.wrappedValue = url.path }
                }
                .controlSize(.small)
            }
        }
    }

    private func chooseFile(_ label: String, selected: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "选择" + label
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panels.choose(panel, selected: selected)
    }

    @MainActor private func save() async {
        guard !saving, hasRequiredFields else { return }
        let portText = clean(port)
        if !portText.isEmpty, !(Int(portText).map { (1...65535).contains($0) } ?? false) {
            errorMessage = "端口必须是 1 到 65535 之间的整数。"
            return
        }
        saving = true
        errorMessage = nil
        defer { saving = false }

        var args = ["host", host == nil ? "add" : "update", clean(name)]
        if host != nil { args.append("--replace") }
        if mode == .alias {
            args += ["--alias", clean(alias)]
            let file = clean(configFile)
            if !file.isEmpty { args += ["--config-file", (file as NSString).expandingTildeInPath] }
        } else {
            args += ["--hostname", clean(hostname)]
        }
        args += ["--auth", mode == .directPassword ? "password" : "key"]
        if !clean(username).isEmpty { args += ["--user", clean(username)] }
        if !portText.isEmpty { args += ["--port", portText] }
        let pendingIdentity = mode == .directPassword ? nil : pastedIdentity
        let path = pendingIdentity?.url.path ?? clean(identityFile)
        if mode != .directPassword, !path.isEmpty {
            guard path.hasPrefix("/") || path.hasPrefix("~/") else {
                errorMessage = "私钥路径须以 / 或 ~/ 开头，也可点「选择文件…」。"
                return
            }
            args += ["--identity", path]
        }
        let separators = CharacterSet(charactersIn: ",，").union(.newlines)
        for service in services.components(separatedBy: separators).map(clean) where !service.isEmpty {
            args += ["--service", service]
        }
        var secret = mode == .directPassword && !password.isEmpty ? Data(password.utf8) : nil
        defer {
            if let count = secret?.count { secret?.resetBytes(in: 0..<count) }
        }
        if secret != nil { args.append("--password-stdin") }
        do {
            try await workspace.change(args, input: secret)
            password = ""
            pendingIdentity?.retainFile()
            pastedIdentity = nil
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct GroupEditor: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    private let group: ServerGroup?
    private let onRename: (String, String) -> Void

    @State private var name: String
    @State private var members: Set<String>
    @State private var search = ""
    @State private var saving = false
    @State private var errorMessage: String?

    init(group: ServerGroup?, initialMembers: [String] = [], onRename: @escaping (String, String) -> Void = { _, _ in }) {
        self.group = group
        self.onRename = onRename
        _name = State(initialValue: group?.name ?? "")
        _members = State(initialValue: Set(group?.hosts ?? initialMembers))
    }

    private var visibleHosts: [Host] {
        let query = clean(search)
        guard !query.isEmpty else { return workspace.hosts }
        return workspace.hosts.filter { host in
            [host.name, host.hostname ?? "", host.alias ?? ""].contains {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeskSectionHeader(title: group == nil ? "新建分组" : "编辑分组")
                .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    EditorBlock(title: "分组名称") {
                        TextField("组名", text: $name, prompt: Text("例如 商城测试"))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("组成员").font(.headline)
                            Spacer()
                            Text("已选 \(members.count) 台").font(.callout).foregroundStyle(DeskPalette.muted)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            if !workspace.hosts.isEmpty {
                                HStack(spacing: 8) {
                                    Image(systemName: "magnifyingglass").foregroundStyle(DeskPalette.muted)
                                    TextField("搜索名称、SSH 别名或地址", text: $search)
                                        .textFieldStyle(.plain)
                                }
                                .padding(13)
                                Divider()
                            }
                            if visibleHosts.isEmpty {
                                Text(workspace.hosts.isEmpty ? "还没有服务器，可以保存为空组。" : "没有匹配的服务器。")
                                    .font(.callout).foregroundStyle(DeskPalette.muted)
                                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ForEach(visibleHosts, id: \.name) { host in
                                if host.id != visibleHosts.first?.id { Divider().padding(.horizontal, 14) }
                                Toggle(isOn: membership(for: host.name)) {
                                    HStack {
                                        Text(host.name).lineLimit(1)
                                        Spacer()
                                        Text(host.alias ?? host.hostname ?? "")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(DeskPalette.muted).lineLimit(1).truncationMode(.middle)
                                    }
                                }
                                .toggleStyle(.checkbox).padding(.horizontal, 14).padding(.vertical, 9)
                            }
                        }
                        .deskCard()
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 20)
            }
            .disabled(saving)
            EditorActions(error: errorMessage, saving: saving, canSave: !clean(name).isEmpty,
                          cancel: { dismiss() }, save: { Task { await save() } })
        }
        .frame(width: 510, height: 500)
        .background(DeskPalette.canvas)
        .tint(DeskPalette.accent).interactiveDismissDisabled(saving)
    }

    private func membership(for name: String) -> Binding<Bool> {
        Binding(get: { members.contains(name) }, set: { selected in
            if selected { members.insert(name) } else { members.remove(name) }
        })
    }

    @MainActor private func save() async {
        guard !saving, !clean(name).isEmpty else { return }
        saving = true
        errorMessage = nil
        defer { saving = false }
        var args = ["group", "set"]
        let next = clean(name).precomposedStringWithCanonicalMapping
        if let group { args += ["--from", group.name] } else { args.append("--new") }
        args += [next] + members.sorted()
        do {
            try await workspace.change(args)
            if let group, group.name != next { onRename(group.name, next) }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
