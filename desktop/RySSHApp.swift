import AppKit
import SwiftUI

@main
struct RySSHApp: App {
    @StateObject private var workspace = Workspace()
    @StateObject private var aiSettings = AIModelSettings()
    @State private var requestedPasteLabel: String?

    init() {
        if CommandLine.arguments.dropFirst().first == "--ssh-credential" {
            exit(SSHCredentialCommand.run(Array(CommandLine.arguments.dropFirst(2))))
        }
        if CommandLine.arguments.dropFirst().first == "--ssh-askpass" {
            exit(SSHLoginDialog.run())
        }
    }

    var body: some Scene {
        Window("RySSH", id: "workspace") {
            ConsoleView(requestedPasteLabel: $requestedPasteLabel)
                .environmentObject(workspace)
                .environmentObject(aiSettings)
                .frame(minWidth: 900, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) { }
        }

        Settings {
            RySSHSettingsView(requestedPasteLabel: $requestedPasteLabel)
                .environmentObject(workspace)
                .environmentObject(aiSettings)
        }
        .windowResizability(.contentSize)
    }
}

private enum Editor: Identifiable {
    case host(Host?), group(ServerGroup?), termius, mcpConnection
    var id: String {
        switch self {
        case .host(let host): return "host-" + (host?.name ?? "")
        case .group(let group): return "group-" + (group?.name ?? "")
        case .termius: return "termius"
        case .mcpConnection: return "mcp-connection"
        }
    }
}

private enum Remove: Identifiable {
    case host(String), group(String), session(Session)
    var id: String {
        switch self {
        case .host(let name): return "host-" + name
        case .group(let name): return "group-" + name
        case .session(let session): return session.id.uuidString
        }
    }
    @MainActor var title: String {
        switch self {
        case .host(let name): return "移除服务器「" + name + "」？"
        case .group(let name): return "移除分组「" + name + "」？"
        case .session(let session): return "断开「" + session.name + "」的 SSH 会话？"
        }
    }
    var detail: String {
        switch self {
        case .host: return "这台主机会从清单和分组中移除。"
        case .group: return "组内的服务器会保留在本机清单。"
        case .session: return "终端中正在运行的前台程序可能会退出。"
        }
    }
}

private struct ConsoleView: View {
    @StateObject private var panels = NativePanels()
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.openSettings) private var openSettings
    @Binding var requestedPasteLabel: String?
    @State private var page: Page = .library
    @State private var workspacePage: Page = .library
    @State private var searches: [Page: String] = [:]
    @State private var lastHosts: [Page: String] = [:]
    @State private var editor: Editor?
    @State private var remove: Remove?
    @State private var sessions: [Session] = []
    @State private var transferring: Set<UUID> = []
    @State private var notice: String?
    @State private var didLoad = false

    @AppStorage("ryssh.library.grid") private var gridLayout = true
    @FocusState private var searchFocused: Bool

    private var showingSession: Bool {
        if case .session = page { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            if !sessions.isEmpty {
                SessionTabs(sessions: sessions, page: $page, workspacePage: workspacePage,
                            transferring: transferring, onClose: requestClose,
                            onNew: { page = .library })
            }
            // A hidden PTY must keep the same number of columns when the
            // workspace sidebar appears. Only the library owns the sidebar.
            ZStack {
                if !showingSession {
                    HStack(spacing: 0) {
                        sidebar
                        pageBody.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .background(DeskPalette.canvas)
                }
                ForEach(sessions) { session in
                    let visible = page == .session(session.id)
                    sessionBody(session)
                        .opacity(visible ? 1 : 0)
                        .allowsHitTesting(visible)
                        .accessibilityHidden(!visible)
                        .zIndex(visible ? 1 : -1)
                }
            }
        }
        .background(sessions.isEmpty ? DeskPalette.canvas : TerminalTheme.bar, ignoresSafeAreaEdges: .top)
        .ignoresSafeArea(.container, edges: sessions.isEmpty ? [] : .top)
        .task {
            await workspace.reload()
            didLoad = true
        }
        .background(NativePanelAnchor(panels: panels))
        .tint(DeskPalette.accent)
        .onChange(of: page) { _, next in
            notice = nil
            searchFocused = false
            if !showingSession { workspacePage = next }
        }
        .sheet(item: $editor) { sheet in
            switch sheet {
            case .host(let host): HostEditor(host: host).environmentObject(workspace)
            case .group(let group): GroupEditor(group: group, onRename: groupRenamed).environmentObject(workspace)
            case .termius: TermiusImportPane().environmentObject(workspace)
            case .mcpConnection: MCPConnectionPane()
            }
        }
        .alert(item: $remove) { item in
            Alert(title: Text(item.title), message: Text(item.detail),
                  primaryButton: .destructive(Text(removalButton(item))) { confirm(item) },
                  secondaryButton: .cancel(Text("取消")))
        }
        .alert("RySSH", isPresented: Binding(get: { workspace.errorMessage != nil }, set: { if !$0 { workspace.errorMessage = nil } })) {
            Button("好") { workspace.errorMessage = nil }
        } message: { Text(workspace.errorMessage ?? "") }
    }

    private func removalButton(_ item: Remove) -> String {
        if case .session = item { return "断开" }
        return "移除"
    }

    private func confirm(_ item: Remove) {
        switch item {
        case .session(let session): close(session)
        case .host(let name):
            perform { try await workspace.change(["host", "remove", name]) }
        case .group(let name):
            perform { try await workspace.change(["group", "remove", name]) }
        }
    }

    @ViewBuilder private var pageBody: some View {
        switch page {
        case .files: library(title: "SFTP 文件", group: nil, filesOnly: true)
        case .library: library(title: "服务器", group: nil, filesOnly: false)
        case .group(let name):
            if let group = workspace.groups.first(where: { $0.name == name }) {
                library(title: group.name, group: group, filesOnly: false)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "folder.badge.questionmark").font(.title)
                    Text("分组「\(name)」已删除").font(.headline)
                    Button("返回服务器清单") { page = .library }.buttonStyle(DeskButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .session: EmptyView()
        }
    }

    @ViewBuilder private func sessionBody(_ session: Session) -> some View {
        if session.kind == .ssh {
            TerminalPane(host: session.host, progress: session.progress, verify: session.verify,
                         isActive: page == .session(session.id), onClose: { close(session) },
                         onFiles: { start($0, .sftp) })
        } else {
            SFTPPane(host: session.host) { busy in
                if busy { transferring.insert(session.id) } else { transferring.remove(session.id) }
            }
        }
    }

    private func requestClose(_ session: Session) {
        guard !transferring.contains(session.id) else { return }
        if session.kind == .ssh, session.progress.ended == nil {
            remove = .session(session)
        } else { close(session) }
    }

    private func groupRenamed(_ previous: String, _ name: String) {
        let old = Page.group(previous), next = Page.group(name)
        searches[next] = searches.removeValue(forKey: old)
        lastHosts[next] = lastHosts.removeValue(forKey: old)
        for index in sessions.indices where sessions[index].origin == old {
            sessions[index].origin = next
        }
        if page == old { page = next }
        if workspacePage == old { workspacePage = next }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                    .frame(width: 39, height: 39).accessibilityHidden(true)
                Text("RySSH").font(.system(size: 22, weight: .bold)).tracking(-0.8)
                    .foregroundStyle(DeskPalette.ink)
            }
            .padding(.horizontal, 19).padding(.top, 18).padding(.bottom, 27)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    sidebarCaption("工作区")
                    navigation("服务器", icon: "square.grid.2x2", target: .library)
                    navigation("SFTP 文件", icon: "folder", target: .files)
                    sidebarAction("MCP 连接", icon: "point.3.connected.trianglepath.dotted", sheet: .mcpConnection)
                    HStack {
                        sidebarCaption("服务器分组")
                        Spacer()
                        Button { editor = .group(nil) } label: {
                            Image(systemName: "plus").frame(width: 24, height: 24)
                        }.buttonStyle(.plain).help("新建分组").accessibilityLabel("新建分组")
                    }
                    .padding(.trailing, 4).padding(.top, 22)
                    if workspace.groups.isEmpty {
                        Button("创建分组") { editor = .group(nil) }
                            .buttonStyle(.plain).padding(.horizontal, 12).padding(.vertical, 8)
                    }
                    ForEach(workspace.groups) { group in
                        navigation(group.name, icon: "folder", target: .group(group.name), count: group.hosts.count)
                            .contextMenu {
                                Button("编辑分组") { editor = .group(group) }
                                Button("移除分组", role: .destructive) { remove = .group(group.name) }
                            }
                    }
                }.padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            Rectangle().fill(DeskPalette.line).frame(height: 1).padding(.horizontal, 16)
            SettingsLink {
                sidebarActionLabel("设置", icon: "gearshape")
            }
            .buttonStyle(.plain).padding(.horizontal, 12).padding(.top, 6)
            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                Text("本机清单").font(.system(size: 12, weight: .medium))
                Spacer()
                Button { perform { await workspace.reload() } } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 24, height: 24)
                }.buttonStyle(.plain).help("刷新清单").accessibilityLabel("刷新清单")
            }
            .foregroundStyle(DeskPalette.muted).padding(.horizontal, 22).padding(.vertical, 10)
        }
        .foregroundStyle(DeskPalette.muted).frame(width: 196)
        .background(DeskPalette.sidebar.ignoresSafeArea())
        .overlay(alignment: .trailing) { Rectangle().fill(DeskPalette.line).frame(width: 1).ignoresSafeArea() }
    }

    private func sidebarCaption(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(DeskPalette.muted)
            .padding(.leading, 11).padding(.bottom, 4)
    }

    private func sidebarAction(_ title: String, icon: String, sheet: Editor) -> some View {
        Button { editor = sheet } label: { sidebarActionLabel(title, icon: icon) }
            .buttonStyle(.plain)
    }

    private func sidebarActionLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).frame(width: 18)
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer(minLength: 2)
        }
        .foregroundStyle(DeskPalette.ink)
        .padding(.horizontal, 10).frame(height: 35).contentShape(Rectangle())
    }

    private func navigation(_ title: String, icon: String, target: Page, count: Int? = nil) -> some View {
        let active = page == target
        return Button { page = target } label: {
            HStack(spacing: 11) {
                Image(systemName: icon).font(.system(size: 14, weight: .medium)).frame(width: 18)
                Text(title).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 13, weight: active ? .semibold : .regular))
                Spacer(minLength: 2)
                if let count { Text(String(count)).font(.system(size: 11).monospacedDigit()) }
            }
            .foregroundStyle(active ? DeskPalette.accent : DeskPalette.ink)
            .padding(.horizontal, 10).frame(height: 35).contentShape(Rectangle())
            .background(active ? DeskPalette.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func library(title: String, group: ServerGroup?, filesOnly: Bool) -> some View {
        let origin: Page = group.map { .group($0.name) } ?? (filesOnly ? .files : .library)
        let search = Binding(get: { searches[origin] ?? "" }, set: { searches[origin] = $0 })
        let query = search.wrappedValue
        let scope = group.map { Set($0.hosts) }
        let allHosts = workspace.hosts.filter { scope?.contains($0.name) ?? true }
        let hosts = allHosts.filter { host in
            query.isEmpty || [host.name, host.alias ?? "", host.hostname ?? "", host.username ?? ""]
                .contains(where: { $0.localizedCaseInsensitiveContains(query) })
        }
        let total = String(allHosts.count) + " 台服务器"
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                DeskSectionHeader(title: title, subtitle: filesOnly ? total :
                    (group == nil ? total + "  ·  " + String(workspace.groups.count) + " 个分组" : total))
                Spacer(minLength: 8)
                if let group { Button("编辑分组") { editor = .group(group) }.buttonStyle(DeskButtonStyle()) }
                if !filesOnly {
                    Menu {
                        Button("从 Termius 导入…") { editor = .termius }
                        Button("从 SSH 配置导入…") { importHosts() }
                    } label: {
                        Label("导入", systemImage: "tray.and.arrow.down")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .fixedSize().controlSize(.large).help("从 Termius 或 SSH 配置导入")
                }
                Button { editor = .host(nil) } label: { Label("添加服务器", systemImage: "plus") }
                    .buttonStyle(DeskButtonStyle(primary: true))
            }
            .padding(.bottom, 24)
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DeskPalette.muted)
                    TextField("搜索名称、地址或 SSH 别名", text: search)
                        .textFieldStyle(.plain).focused($searchFocused).font(.system(size: 12))
                    if !query.isEmpty {
                        Button { search.wrappedValue = ""; searchFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 11).frame(maxWidth: 400).frame(height: 33)
                .background(DeskPalette.panel, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(searchFocused ? DeskPalette.accent : DeskPalette.line).allowsHitTesting(false) }
                Spacer()
                if !hosts.isEmpty {
                    Text(filesOnly ? "双击打开 SFTP" : "双击连接 SSH")
                        .font(.caption).foregroundStyle(DeskPalette.muted)
                }
                Picker("显示方式", selection: $gridLayout) {
                    Image(systemName: "square.grid.2x2").accessibilityLabel("卡片视图").tag(true)
                    Image(systemName: "list.bullet").accessibilityLabel("列表视图").tag(false)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 75).help("切换卡片或列表视图")
            }
            .padding(.bottom, 16)
            if let notice {
                Text(notice).font(.callout).foregroundStyle(DeskPalette.muted).padding(.bottom, 10)
            }
            if hosts.isEmpty {
                VStack(spacing: 13) {
                    if !didLoad { ProgressView() } else {
                        Image(systemName: !query.isEmpty ? "magnifyingglass" : (filesOnly ? "folder" : "server.rack"))
                            .font(.system(size: 27)).foregroundStyle(DeskPalette.accent)
                        Text(!query.isEmpty ? "没有匹配的服务器" : (group == nil ? "还没有服务器" : "这个分组还没有成员"))
                            .font(.headline)
                        if query.isEmpty {
                            if let group {
                                Button("选择组成员") { editor = .group(group) }.buttonStyle(DeskButtonStyle())
                            } else {
                                Button("从 Termius 导入…") { editor = .termius }.buttonStyle(DeskButtonStyle())
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        if gridLayout {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 245), spacing: 12)], spacing: 12) {
                                ForEach(hosts) { host in
                                    hostRow(host, filesOnly: filesOnly).deskCard()
                                        .overlay { hostHighlight(host, origin: origin) }
                                        .id(host.id)
                                }
                            }.padding(1)
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(hosts) { host in
                                    hostRow(host, filesOnly: filesOnly)
                                        .overlay { hostHighlight(host, origin: origin) }
                                        .id(host.id)
                                    if host.id != hosts.last?.id { Divider().padding(.leading, 62) }
                                }
                            }.deskCard()
                        }
                    }
                    .onAppear {
                        if let name = lastHosts[origin], hosts.contains(where: { $0.id == name }) {
                            reader.scrollTo(name)
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(.horizontal, 27).padding(.top, 19).padding(.bottom, 18)
        .foregroundStyle(DeskPalette.ink)
    }

    @ViewBuilder private func hostHighlight(_ host: Host, origin: Page) -> some View {
        if lastHosts[origin] == host.id {
            RoundedRectangle(cornerRadius: gridLayout ? 12 : 6)
                .strokeBorder(DeskPalette.accent.opacity(0.65), lineWidth: 1.5)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func hostGlyph(_ host: Host, filesOnly: Bool) -> some View {
        ZStack {
            if filesOnly {
                Image(systemName: "folder").font(.system(size: 17, weight: .medium))
                    .foregroundStyle(DeskPalette.accent)
            } else {
                RackGlyph().frame(width: 22, height: 22)
            }
        }
        .frame(width: 37, height: 37)
        .background(DeskPalette.selection.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .bottomTrailing) {
            if !filesOnly {
                HStack(spacing: -2) {
                    ForEach(sessions.filter { $0.kind == .ssh && $0.host == host }.suffix(3)) { session in
                        SessionIndicator(progress: session.progress)
                    }
                }
                .offset(x: 2, y: 2)
            }
        }
    }

    private func hostDescription(_ host: Host) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(host.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Text(destination(host)).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                .truncationMode(.middle).foregroundStyle(DeskPalette.muted)
        }
    }

    private func hostRow(_ host: Host, filesOnly: Bool) -> some View {
        HStack(spacing: 0) {
            hostConnectionTarget(host, filesOnly: filesOnly) {
                HStack(spacing: 12) {
                    hostGlyph(host, filesOnly: filesOnly)
                    hostDescription(host)
                    Spacer(minLength: 8)
                }
                .padding(.leading, 13)
                .frame(minHeight: gridLayout ? 76 : 60)
            }
            hostMenu(host, filesOnly: filesOnly).padding(.trailing, 11)
        }
        .modifier(HostHover())
    }

    private func hostConnectionTarget<Content: View>(_ host: Host, filesOnly: Bool,
                                                     @ViewBuilder content: () -> Content) -> some View {
        let kind: SessionKind = filesOnly ? .sftp : .ssh
        let actionLabel = filesOnly ? "打开 SFTP" : "连接 SSH"
        return content()
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { start(host, kind) }
            .focusable(interactions: .activate)
            .onKeyPress(.return) {
                start(host, kind)
                return .handled
            }
            .onKeyPress(.space) {
                start(host, kind)
                return .handled
            }
            .help(host.name + "\n" + destination(host))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(host.name)
            .accessibilityValue(destination(host))
            .accessibilityHint(actionLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { start(host, kind) }
    }

    private func hostMenu(_ host: Host, filesOnly: Bool) -> some View {
        Menu {
            Button(filesOnly ? "打开 SFTP" : "连接 SSH") { start(host, filesOnly ? .sftp : .ssh) }
            Divider()
            Button("编辑服务器") { editor = .host(host) }
            if !filesOnly { Button("交互验证 SSH 指纹") { start(host, .ssh, verify: true) } }
            if host.auth == "keychain" {
                Button("保存登录密码…") { perform { try await workspace.openPasswordEntry(host, panels: panels) } }
                Button("迁移旧钥匙串密码…") {
                    perform {
                        try await Task.detached(priority: .userInitiated) { try BatchPasswordStore.migrate(host) }.value
                        notice = "已迁移到 RySSH 本机加密存储。"
                    }
                }
            }
            if host.auth == "key", host.hostname != nil, let label = host.keyLabel {
                Button("为同标签主机选择私钥文件…") { chooseKey(for: label) }
                if workspace.hosts.contains(where: { $0.keyLabel == label && $0.auth == "key" && $0.hostname != nil && $0.identityFile == nil }) {
                    Button("为同标签主机粘贴私钥…") {
                        requestedPasteLabel = label
                        openSettings()
                    }
                }
            }
            if !filesOnly { Button("在系统终端中打开") { attempt { try workspace.openTerminal(host) } } }
            Divider()
            Button("移除服务器", role: .destructive) { remove = .host(host.name) }
        } label: { Image(systemName: "ellipsis").frame(width: 23, height: 24) }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .tint(DeskPalette.muted).accessibilityLabel(host.name + "的更多操作")
    }

    private func destination(_ host: Host) -> String {
        if let alias = host.alias { return "SSH · " + alias }
        return (host.username.map { $0 + "@" } ?? "") + (host.hostname ?? "") + (host.port.map { ":" + String($0) } ?? "")
    }

    private func chooseKey(for label: String) {
        let targets = workspace.hosts.filter {
            $0.hostname != nil && $0.auth == "key" && $0.keyLabel == label && $0.identityFile == nil
        }
        guard !targets.isEmpty else {
            notice = "标签「" + label + "」的主机都已设置私钥文件。"
            return
        }
        let panel = NSOpenPanel()
        panel.title = "为「" + label + "」选择本机私钥"
        panel.message = "将为同标签下尚未指定私钥的主机设置此文件，当前共有 " + String(targets.count) + " 台。"
        panel.prompt = "匹配私钥"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panels.choose(panel) { url in
            perform { notice = try await workspace.applyKeyFiles([label: url], expected: targets) }
        }
    }

    private func start(_ host: Host, _ kind: SessionKind, verify: Bool = false) {
        let origin = showingSession ? workspacePage : page
        lastHosts[origin] = host.name
        if kind == .sftp, let index = sessions.firstIndex(where: { $0.host == host && $0.kind == .sftp }) {
            sessions[index].origin = origin
            page = .session(sessions[index].id)
            return
        }
        let siblings = sessions.filter { $0.kind == kind && $0.host.name == host.name }
        let number = (siblings.map(\.number).max() ?? 0) + 1
        let session = Session(host: host, kind: kind, verify: verify, number: number, origin: origin)
        sessions.append(session)
        page = .session(session.id)
    }

    private func close(_ session: Session) {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        let closed = sessions.remove(at: index)
        transferring.remove(closed.id)
        guard page == .session(closed.id) else { return }
        lastHosts[closed.origin] = closed.host.name
        if sessions.isEmpty { page = closed.origin }
        else { page = .session(sessions[min(index, sessions.count - 1)].id) }
    }

    private func importHosts() {
        let panel = NSOpenPanel()
        panel.message = "选择包含 Host 别名的 SSH 配置文件"
        panel.prompt = "导入"
        panel.showsHiddenFiles = true
        let defaultFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
        panel.directoryURL = defaultFile.deletingLastPathComponent()
        panels.choose(panel) { url in
            let options = url.standardizedFileURL == defaultFile.standardizedFileURL ? [] : ["--file", url.path]
            perform {
                let result = try await workspace.command(["host","import"] + options)
                await workspace.reload()
                notice = result.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { do { try await operation() } catch { workspace.errorMessage = error.localizedDescription } }
    }
    private func attempt(_ operation: () throws -> Void) {
        do { try operation() } catch { workspace.errorMessage = error.localizedDescription }
    }
}

private struct HostHover: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content.background(DeskPalette.accent.opacity(hovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 11))
            .onHover { hovering = $0 }
    }
}

private struct SessionIndicator: View {
    @ObservedObject var progress: SSHConnectionProgress

    var body: some View {
        Circle().fill(progress.connectionColor).frame(width: 12, height: 12)
            .overlay { Circle().strokeBorder(DeskPalette.panel, lineWidth: 2) }
            .help(progress.connectionLabel)
    }
}
