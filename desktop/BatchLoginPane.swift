import AppKit
import SwiftUI

private struct KeyLabelGroup: Identifiable {
    let label: String
    let hosts: [Host]
    var id: String { label }
    var pending: [Host] { hosts.filter { $0.identityFile == nil } }
}

private enum PasswordPresence: Equatable {
    case missing, saved, unavailable(String)
}

private struct PasswordChoice: Identifiable {
    let host: Host
    let presence: PasswordPresence
    var id: String { host.name }
    var canSelect: Bool {
        switch presence {
        case .missing: return true
        case .saved: return host.auth == "key"
        case .unavailable: return false
        }
    }
    var detail: String {
        switch presence {
        case .missing: return host.auth == "key" ? "录入后切换为密码登录" : "待录入密码"
        case .saved: return host.auth == "key" ? "可切换到已有密码" : "已配置密码"
        case .unavailable(let detail): return detail
        }
    }
}

private func loginAddress(_ host: Host) -> String {
    let raw = host.hostname ?? host.alias ?? ""
    let address = raw.contains(":") ? "[" + raw + "]" : raw
    return (host.username.map { $0 + "@" } ?? "") + address + ":" + String(host.port ?? 22)
}

private struct LoginResult: Identifiable {
    let name, detail: String
    let ok: Bool
    var id: String { name }
}

private enum LoginMode { case keys, passwords }

private enum BatchIdentityChoice {
    case file(URL)
    case pasted(PastedIdentity)

    var url: URL {
        switch self {
        case .file(let url): return url
        case .pasted(let identity): return identity.url
        }
    }

    var provisional: PastedIdentity? {
        if case .pasted(let identity) = self { return identity }
        return nil
    }
}

private struct PasteLabel: Identifiable {
    let id: String
}

@MainActor
struct BatchLoginPane: View {
    @StateObject private var panels = NativePanels()
    @EnvironmentObject private var workspace: Workspace
    @State private var expandedLabels: Set<String> = []
    @State private var mode = LoginMode.keys
    @Binding private var requestedPasteLabel: String?
    @State private var pasteLabel: PasteLabel?
    @State private var choices: [String: BatchIdentityChoice] = [:]
    @State private var applyingKeys = false
    @State private var passwordRows: [PasswordChoice] = []
    @State private var selected: Set<String> = []
    @State private var results: [LoginResult] = []
    @State private var busy: String?
    @State private var stopping = false
    @State private var passwordJob: Task<Void, Never>?
    @State private var lookupJob: Task<[PasswordChoice], Never>?
    @State private var visible = true
    @State private var notice: String?
    @State private var errorMessage: String?

    init(requestedPasteLabel: Binding<String?> = .constant(nil)) {
        _requestedPasteLabel = requestedPasteLabel
    }

    private var keyGroups: [KeyLabelGroup] {
        var groups: [String: [Host]] = [:]
        for host in workspace.hosts where host.auth == "key" && host.hostname != nil {
            if let label = host.keyLabel { groups[label, default: []].append(host) }
        }
        return groups.keys.sorted().map { KeyLabelGroup(label: $0, hosts: groups[$0] ?? []) }
    }

    private var chosenPasswords: [PasswordChoice] {
        passwordRows.filter { selected.contains($0.id) && $0.canSelect }
    }

    var body: some View {
        GeometryReader { area in
            let gutter: CGFloat = area.size.width < 680 ? 20 : 32
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        DeskSectionHeader(title: "批量配置登录", subtitle: "管理本机全部服务器的登录凭据")
                        HStack(spacing: 4) {
                            modeButton(.keys, "匹配私钥", "key")
                            modeButton(.passwords, "共用密码", "lock")
                        }
                        .padding(4)
                        .background(DeskPalette.line.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                        .disabled(busy != nil)
                        Group {
                            if mode == .keys { keysForm } else { passwordForm }
                        }
                        .disabled(busy != nil)
                    }
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, gutter).padding(.vertical, 26)
                }
                footer.padding(.horizontal, gutter).padding(.vertical, 14)
                    .background(DeskPalette.panel)
                    .overlay(alignment: .top) { Rectangle().fill(DeskPalette.line).frame(height: 1) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DeskPalette.canvas)
        .background(NativePanelAnchor(panels: panels))
        .tint(DeskPalette.accent)
        .sheet(item: $pasteLabel) { label in
            PasteIdentitySheet(target: "密钥标签 · " + label.id) { identity in
                guard keyGroups.contains(where: { $0.label == label.id && !$0.pending.isEmpty }) else {
                    identity.discard()
                    errorMessage = "这个标签已没有待匹配的服务器。"
                    return
                }
                setChoice(.pasted(identity), for: label.id)
                errorMessage = nil
                notice = "私钥已暂存，点击「应用所选私钥」后生效。"
            }
        }
        .onChange(of: requestedPasteLabel, initial: true) { _, _ in openRequestedPaste() }
        .onChange(of: busy) { _, new in if new == nil { openRequestedPaste() } }
        .onChange(of: workspace.hosts) { _, _ in
            if !applyingKeys { removeInactiveChoices() }
        }
        .task(id: mode) {
            notice = nil
            errorMessage = nil
            if mode == .passwords {
                selected.removeAll()
                await inspectPasswords(reload: true)
            }
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            passwordJob?.cancel()
            lookupJob?.cancel()
            if !applyingKeys { discardPastedChoices() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            if !applyingKeys { discardPastedChoices() }
        }
    }

    private func modeButton(_ value: LoginMode, _ title: String, _ icon: String) -> some View {
        Button { mode = value } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: mode == value ? .semibold : .medium))
                .padding(.horizontal, 13).padding(.vertical, 7)
                .foregroundStyle(mode == value ? DeskPalette.accent : DeskPalette.muted)
                .background(mode == value ? DeskPalette.panel : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(mode == value ? .isSelected : [])
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red).textSelection(.enabled)
            } else if let notice {
                Text(notice).foregroundStyle(DeskPalette.muted).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                if let busy {
                    ProgressView().controlSize(.small)
                    Text(busy)
                } else if mode == .keys {
                    Text("已选 \(choices.count) 个标签")
                } else {
                    Text("已选 \(chosenPasswords.count) 台服务器")
                }
                Spacer(minLength: 4)
                if passwordJob != nil {
                    Button(stopping ? "正在停止…" : "停止后续主机") {
                        stopping = true
                        passwordJob?.cancel()
                    }
                    .buttonStyle(DeskButtonStyle(primary: false)).disabled(stopping)
                }
                if mode == .keys {
                    Button("应用所选私钥") { Task { await applyKeys() } }
                        .buttonStyle(DeskButtonStyle(primary: true))
                        .disabled(choices.isEmpty || busy != nil)
                } else {
                    Button(chosenPasswords.isEmpty || chosenPasswords.contains { $0.presence == .missing } ? "录入共用密码…" : "使用已有密码") {
                        startPasswords()
                    }
                    .buttonStyle(DeskButtonStyle(primary: true))
                    .disabled(chosenPasswords.isEmpty || busy != nil)
                }
            }
            .foregroundStyle(DeskPalette.muted)
        }
        .font(.callout)
    }

    private var keysForm: some View {
        let groups = keyGroups
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("密钥标签").font(.headline)
                    Text("\(groups.count) 个标签 · \(groups.reduce(0) { $0 + $1.pending.count }) 台服务器待匹配")
                        .font(.callout).foregroundStyle(DeskPalette.muted)
                }
                Spacer()
                Button { chooseMultipleKeys() } label: { Label("选择多份私钥…", systemImage: "folder") }
                    .buttonStyle(DeskButtonStyle(primary: false))
                    .disabled(!groups.contains { !$0.pending.isEmpty })
            }
            VStack(alignment: .leading, spacing: 0) {
                if groups.isEmpty {
                    emptyState("key", "没有密钥标签", "导入带密钥标签的服务器后，可在这里为它们选择本机私钥。")
                }
                ForEach(groups) { group in
                    if group.id != groups.first?.id { Divider().padding(.horizontal, 15) }
                    keyRow(group)
                }
            }
            .deskCard()
            Text("可按文件名匹配标签，.pem 和 .key 后缀可省略。已配置私钥的服务器会保留原文件。")
                .font(.callout).foregroundStyle(DeskPalette.muted)
        }
    }

    private func keyRow(_ group: KeyLabelGroup) -> some View {
        let chosen = choices[group.label]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    if expandedLabels.contains(group.id) { expandedLabels.remove(group.id) }
                    else { expandedLabels.insert(group.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: expandedLabels.contains(group.id) ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.medium)).frame(width: 9).foregroundStyle(DeskPalette.muted)
                        Image(systemName: "key.fill").font(.system(size: 15))
                            .frame(width: 34, height: 34)
                            .foregroundStyle(DeskPalette.accent)
                            .background(DeskPalette.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.label).font(.headline).lineLimit(1).truncationMode(.middle).help(group.label)
                            Text(group.pending.isEmpty ? "\(group.hosts.count) 台服务器" : "\(group.pending.count) / \(group.hosts.count) 台待匹配")
                                .font(.caption).foregroundStyle(DeskPalette.muted)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(group.label)，\(group.hosts.count) 台服务器")
                .accessibilityValue(expandedLabels.contains(group.id) ? "已展开" : "已折叠")
                Spacer(minLength: 0)
                if let chosen {
                    Text(chosen.provisional == nil ? chosen.url.lastPathComponent : "已粘贴")
                        .font(.callout).foregroundStyle(DeskPalette.accent)
                        .lineLimit(1).truncationMode(.middle)
                        .help(chosen.provisional == nil ? chosen.url.path : "已暂存，等待应用")
                    Button { setChoice(nil, for: group.label) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(DeskPalette.muted).accessibilityLabel("清除 \(group.label) 所选私钥")
                }
                if !group.pending.isEmpty {
                    Button(chosen == nil ? "选择文件…" : "更改…") { chooseOneKey(group.label) }
                        .buttonStyle(DeskButtonStyle(primary: false)).fixedSize()
                    Button("粘贴私钥…") { pasteLabel = PasteLabel(id: group.label) }
                        .buttonStyle(DeskButtonStyle(primary: false)).fixedSize()
                } else {
                    Label("已配置", systemImage: "checkmark.circle")
                        .font(.callout).foregroundStyle(DeskPalette.muted)
                }
            }
            .padding(.horizontal, 15).padding(.vertical, 12)
            if expandedLabels.contains(group.id) {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(group.hosts) { host in
                        HStack {
                            Text(host.name).lineLimit(1).help(host.name)
                            Text(loginAddress(host)).font(.system(.caption, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(DeskPalette.muted).help(loginAddress(host))
                            Spacer()
                            Text(host.identityFile == nil ? "待匹配" : "已配置").foregroundStyle(DeskPalette.muted)
                        }
                    }
                }
                .font(.callout).padding(.leading, 43).padding(.trailing, 16).padding(.bottom, 14)
            }
        }
    }

    private func emptyState(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.title2).foregroundStyle(DeskPalette.accent).padding(.bottom, 2)
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(DeskPalette.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(24)
    }

    private var passwordForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("登录目标").font(.headline)
                    Text("只勾选确实使用同一密码的服务器。").font(.callout).foregroundStyle(DeskPalette.muted)
                }
                Spacer()
                Button { Task { await inspectPasswords(reload: true) } } label: {
                    Label("刷新状态", systemImage: "arrow.clockwise")
                }
                .buttonStyle(DeskButtonStyle(primary: false))
            }
            VStack(alignment: .leading, spacing: 0) {
                if passwordRows.isEmpty {
                    if busy != nil {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(24)
                    } else {
                        emptyState("lock", "没有可批量配置的登录目标", "SSH 别名、指定私钥或带密钥标签的服务器可在「编辑服务器」中单独设置。")
                    }
                }
                ForEach(passwordRows) { row in
                    if row.id != passwordRows.first?.id { Divider().padding(.horizontal, 15) }
                    HStack(spacing: 12) {
                        Toggle(isOn: Binding(
                            get: { selected.contains(row.id) }, set: { flag in
                                if flag { selected.insert(row.id) } else { selected.remove(row.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.host.name).font(.headline).lineLimit(1)
                                Text(loginAddress(row.host)).font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(DeskPalette.muted).lineLimit(1).truncationMode(.middle)
                                    .help(loginAddress(row.host))
                            }
                        }
                        .toggleStyle(.checkbox).disabled(!row.canSelect)
                        Spacer()
                        Text(row.detail).font(.caption).foregroundStyle(DeskPalette.muted)
                    }
                    .padding(.horizontal, 15).padding(.vertical, 12)
                }
            }
            .deskCard()
            Text("已有密码可复用。同一用户、地址和端口共用同一份本机加密密码。别名主机或已指定密钥的服务器可在「编辑服务器」中设置。")
                .font(.callout).foregroundStyle(DeskPalette.muted)
            if !results.isEmpty {
                Text("处理结果").font(.headline).padding(.top, 8)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(results) { row in
                        LabeledContent {
                            Text(row.detail).font(.callout).textSelection(.enabled)
                        } label: {
                            Label(row.name, systemImage: row.ok ? "checkmark.circle" : "exclamationmark.circle")
                        }
                    }
                }
                .padding(16).deskCard()
            }
        }
    }

    private func keyPanel(multiple: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = multiple ? "选择要匹配的本机私钥" : "选择本机私钥"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = multiple
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        return panel
    }

    private func chooseOneKey(_ label: String) {
        let panel = keyPanel(multiple: false)
        panels.choose(panel) { url in
            guard keyGroups.contains(where: { $0.label == label && !$0.pending.isEmpty }) else {
                errorMessage = "这个标签已没有待匹配的服务器。"
                return
            }
            setChoice(.file(url), for: label)
            errorMessage = nil
        }
    }

    private func chooseMultipleKeys() {
        let panel = keyPanel(multiple: true)
        panels.open(panel, selected: stageKeys)
    }

    private func stageKeys(_ urls: [URL]) {
        let pending = Set(keyGroups.filter { !$0.pending.isEmpty }.map(\.label))
        var matches: [String: [URL]] = [:]
        var ambiguous: Set<String> = []
        var unmatched: [String] = []
        for url in urls {
            var names: Set<String> = [url.lastPathComponent]
            if ["key", "pem"].contains(url.pathExtension.lowercased()) {
                names.insert(url.deletingPathExtension().lastPathComponent)
            }
            let labels = names.intersection(pending)
            if labels.count == 1, let label = labels.first { matches[label, default: []].append(url) }
            else if labels.isEmpty { unmatched.append(url.lastPathComponent) }
            else { ambiguous.formUnion(labels) }
        }
        for (label, files) in matches where files.count != 1 { ambiguous.insert(label) }
        for label in ambiguous { setChoice(nil, for: label) }
        var added = 0
        for (label, files) in matches where !ambiguous.contains(label) {
            setChoice(.file(files[0]), for: label)
            added += 1
        }
        var notes = ["已按文件名预填 \(added) 个标签，请核对后应用。"]
        if !ambiguous.isEmpty { notes.append("需手动选择：" + ambiguous.sorted().joined(separator: "、") + "。") }
        if !unmatched.isEmpty { notes.append("未匹配文件：" + unmatched.joined(separator: "、") + "。") }
        notice = notes.joined(separator: " ")
        errorMessage = nil
    }

    private func openRequestedPaste() {
        guard let label = requestedPasteLabel, busy == nil else { return }
        requestedPasteLabel = nil
        mode = .keys
        if keyGroups.contains(where: { $0.label == label && !$0.pending.isEmpty }) {
            pasteLabel = PasteLabel(id: label)
        } else {
            errorMessage = "这个标签已没有待匹配的服务器。"
        }
    }

    private func setChoice(_ choice: BatchIdentityChoice?, for label: String) {
        let old = choices[label]?.provisional
        if case .file(let url) = choice,
           let existing = choices.values.first(where: { $0.provisional != nil && $0.url.standardizedFileURL == url.standardizedFileURL }) {
            choices[label] = existing
        } else {
            choices[label] = choice
        }
        if let old, !choices.values.contains(where: { $0.provisional === old }) { old.discard() }
    }

    private func discardPastedChoices() {
        let pasted = choices.filter { $0.value.provisional != nil }
        for label in pasted.keys { setChoice(nil, for: label) }
    }

    private func removeInactiveChoices() {
        let pending = Set(keyGroups.filter { !$0.pending.isEmpty }.map(\.label))
        for label in Set(choices.keys).subtracting(pending) { setChoice(nil, for: label) }
    }

    private func applyKeys() async {
        guard busy == nil, !choices.isEmpty else { return }
        removeInactiveChoices()
        guard !choices.isEmpty else {
            errorMessage = "所选标签已没有待匹配的服务器。"
            return
        }
        busy = "正在设置私钥…"
        applyingKeys = true
        errorMessage = nil
        notice = nil
        defer { applyingKeys = false; busy = nil }
        let staged = choices
        do {
            let targets = keyGroups.filter { staged[$0.label] != nil }.flatMap(\.pending)
            notice = try await workspace.applyKeyFiles(staged.mapValues(\.url), expected: targets)
            // applyKeyFiles acknowledges the CLI commit even when its subsequent UI refresh fails.
            for choice in staged.values { choice.provisional?.retainFile() }
            choices.removeAll()
        } catch {
            let hadPasted = staged.values.contains { $0.provisional != nil }
            discardPastedChoices()
            removeInactiveChoices()
            errorMessage = error.localizedDescription + (hadPasted ? " 请核对目标，重新粘贴私钥后重试。" : " 请核对当前标签和主机后重试。")
        }
    }

    private func inspectPasswords(reload: Bool) async {
        guard busy == nil else { return }
        busy = "正在检查本机密码…"
        defer { busy = nil }
        if reload { await workspace.reload() }
        guard visible, !Task.isCancelled else { return }
        await refreshRows()
    }

    private func refreshRows() async {
        guard visible else { return }
        let eligible = workspace.hosts.filter(BatchPasswordStore.isEligible)
        let job = Task.detached(priority: .userInitiated) {
            var statuses: [[String]: PasswordPresence] = [:]
            var rows: [PasswordChoice] = []
            for host in eligible {
                if Task.isCancelled { break }
                // Interface names on scoped IPv6 addresses retain their case.
                let account = [host.username ?? "", host.hostname ?? "", String(host.port ?? 22)]
                let state: PasswordPresence
                if let cached = statuses[account] { state = cached }
                else {
                    do {
                        state = try BatchPasswordStore.hasSavedPassword(host) ? .saved : .missing
                    } catch {
                        state = .unavailable("无法检查密码状态：" + error.localizedDescription)
                    }
                    statuses[account] = state
                }
                rows.append(PasswordChoice(host: host, presence: state))
            }
            return rows
        }
        lookupJob = job
        let rows = await job.value
        lookupJob = nil
        guard !job.isCancelled else { return }
        let old = Dictionary(uniqueKeysWithValues: passwordRows.map { ($0.id, $0) })
        passwordRows = rows
        // Keep an explicit selection only while the displayed login target and operation still agree.
        selected.formIntersection(passwordRows.filter { row in
            row.canSelect && old[row.id]?.host == row.host && old[row.id]?.presence == row.presence
        }.map(\.id))
    }

    private func startPasswords() {
        guard busy == nil, passwordJob == nil, !chosenPasswords.isEmpty else { return }
        let targets = chosenPasswords
        busy = "正在配置登录…"
        stopping = false
        errorMessage = nil
        notice = nil
        passwordJob = Task { await applyPasswords(targets) }
    }

    private func sharedPassword(for missing: [Host], preserving existing: [Host]) async -> Data? {
        let dialog = NSAlert()
        dialog.messageText = "为 \(missing.count) 台主机保存同一 SSH 密码"
        dialog.informativeText = "请核对登录目标后输入共用密码。"
        dialog.addButton(withTitle: "共用此密码并保存")
        dialog.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        var lines = missing.map { $0.name + " · " + loginAddress($0) }
        if !existing.isEmpty {
            lines += ["", "以下目标仅切换到已有密码"]
            lines += existing.map { $0.name + " · " + loginAddress($0) }
        }
        let width: CGFloat = 395
        let height = min(132, CGFloat(lines.count) * 18 + 8)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height + 34))
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 34, width: width, height: height)
        scroll.drawsBackground = false
        if let list = scroll.documentView as? NSTextView {
            list.isEditable = false
            list.isRichText = false
            list.drawsBackground = false
            list.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            list.string = lines.joined(separator: "\n")
        }
        content.addSubview(scroll)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        field.placeholderString = "所选主机共用的 SSH 密码"
        field.setAccessibilityLabel("所选主机共用的 SSH 密码")
        content.addSubview(field)
        dialog.accessoryView = content
        dialog.window.initialFirstResponder = field
        defer { field.stringValue = "" }
        guard await panels.response(to: dialog) == .alertFirstButtonReturn else { return nil }
        return Data(field.stringValue.utf8)
    }

    private func applyPasswords(_ targets: [PasswordChoice]) async {
        defer { busy = nil; stopping = false; passwordJob = nil }
        guard !Task.isCancelled else { return }
        let missing = targets.filter { $0.presence == .missing }.map(\.host)
        let existing = targets.filter { $0.presence == .saved }.map(\.host)
        var processed: [BatchPasswordResult] = []
        if !missing.isEmpty {
            guard var bytes = await sharedPassword(for: missing, preserving: existing) else { return }
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard !bytes.isEmpty else { errorMessage = "请输入共用密码。"; return }
            guard !Task.isCancelled else { return }
            processed = await BatchPasswordStore.save(password: bytes, hosts: missing, workspace: workspace)
        }
        if !Task.isCancelled, !existing.isEmpty {
            processed += await BatchPasswordStore.save(password: Data(), hosts: existing, workspace: workspace)
        }
        results = processed.map { LoginResult(name: $0.name, detail: $0.message, ok: $0.succeeded) }
        let successes = results.filter(\.ok).count
        let remaining = targets.count - processed.count
        await refreshRows()
        for item in results where item.ok { selected.remove(item.name) }
        notice = "成功 \(successes) 台，失败 \(processed.count - successes) 台，尚未处理 \(remaining) 台。"
    }
}
