import AppKit
import SwiftUI

struct MCPConnectionPane: View {
    private enum Client: String, CaseIterable, Identifiable {
        case codex = "Codex"
        case cursor = "Cursor"
        case other = "其他客户端"
        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var client = Client.codex
    @State private var copied: String?
    @State private var settings: MCPConnectionSettings?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeskSectionHeader(title: "MCP 连接", subtitle: "在 AI 工具中选择服务器，查询磁盘、服务状态和日志")
                .padding(24)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let settings {
                        Picker("MCP 客户端", selection: $client) {
                            ForEach(Client.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().accessibilityLabel("MCP 客户端")
                        VStack(alignment: .leading, spacing: 12) {
                            switch client {
                            case .codex:
                                Text("在 Codex 的「设置 → MCP 服务器」添加 STDIO 服务器。填写下方信息，保存后重启。")
                                parameter("名称", value: settings.name)
                                parameter("命令", value: settings.command)
                                parameter("参数（每行一项）", value: settings.arguments.joined(separator: "\n"))
                                if let path = settings.inventoryPath {
                                    parameter("环境变量 RYSSH_HOME", value: path)
                                }
                                Text("通过 SSH 代理登录时，可复制下方 TOML 保留代理环境。")
                                    .font(.caption).foregroundStyle(DeskPalette.muted)
                                HStack {
                                    Link("Codex 配置说明", destination: URL(string: "https://learn.chatgpt.com/docs/extend/mcp")!)
                                    Spacer()
                                    copyButton("复制 TOML", value: settings.codex)
                                }
                            case .cursor:
                                Text("将配置合并到 Cursor 的 ~/.cursor/mcp.json。已有 mcpServers 时，将 ryssh-inventory 加入其中。")
                                codePreview(settings.cursor)
                                HStack {
                                    Link("Cursor 配置说明", destination: URL(string: "https://cursor.com/docs/mcp")!)
                                    Spacer()
                                    copyButton("复制 Cursor 配置", value: settings.cursor)
                                }
                            case .other:
                                Text("添加本地 STDIO 服务器。按客户端要求填写命令和参数。")
                                parameter("名称", value: settings.name)
                                parameter("命令", value: settings.command)
                                parameter("参数（每行一项）", value: settings.arguments.joined(separator: "\n"))
                                if let path = settings.inventoryPath {
                                    parameter("环境变量 RYSSH_HOME", value: path)
                                }
                                HStack {
                                    Text("使用 SSH 代理时，需在客户端传入 SSH_AUTH_SOCK。")
                                        .font(.caption).foregroundStyle(DeskPalette.muted)
                                    Spacer()
                                    copyButton("复制 JSON", value: settings.stdio)
                                }
                            }
                        }
                        .font(.callout).foregroundStyle(DeskPalette.ink)
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading).deskCard()

                        VStack(alignment: .leading, spacing: 5) {
                            Text("在对话里选服务器").font(.headline).foregroundStyle(DeskPalette.ink)
                            Text("先说「用 ryssh-inventory 列出服务器」，再说「查一下商城测试机的磁盘使用率」。每次查询都需要指定一台主机。")
                            Text("添加后，这个客户端可查询 RySSH 本机清单。")
                        }
                        .font(.callout).foregroundStyle(DeskPalette.muted)
                    } else if let failure {
                        Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 16)
            }
            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(DeskButtonStyle(primary: true)).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            .background(DeskPalette.panel)
        }
        .frame(width: 592, height: 520)
        .background(DeskPalette.canvas).tint(DeskPalette.accent)
        .onChange(of: client) { _, _ in copied = nil }
        .onAppear {
            do {
                let runtime = try CLIRuntime()
                settings = MCPConnectionSettings(command: runtime.node.path, cli: runtime.cli.path)
            } catch { failure = error.localizedDescription }
        }
    }

    private func parameter(_ label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(DeskPalette.muted)
                codePreview(value)
            }
            copyButton("复制" + label.components(separatedBy: "（")[0], value: value)
                .padding(.top, 14)
        }
    }

    private func codePreview(_ value: String) -> some View {
        Text(value).font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(DeskPalette.inset, in: RoundedRectangle(cornerRadius: 6))
    }

    private func copyButton(_ label: String, value: String) -> some View {
        Button(copied == label ? "已复制" : label) {
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(value, forType: .string) { copied = label }
        }
        .buttonStyle(DeskButtonStyle()).fixedSize()
    }
}

private struct MCPConnectionSettings {
    let name = "ryssh-inventory"
    let command: String
    let cli: String
    let inventoryPath: String?

    init(command: String, cli: String) {
        self.command = command
        self.cli = cli
        let configured = ProcessInfo.processInfo.environment["RYSSH_HOME"]
        inventoryPath = configured.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.path }
    }

    var arguments: [String] { [cli, "mcp", "--all-hosts"] }

    var codex: String {
        var config = """
            [mcp_servers.\(name)]
            command = \(json(command))
            args = \(json(arguments))
            env_vars = ["SSH_AUTH_SOCK"]
            """
        if let inventoryPath {
            config += "\n\n[mcp_servers.\(name).env]\nRYSSH_HOME = \(json(inventoryPath))"
        }
        return config
    }

    var cursor: String {
        var entry = launcher
        entry["type"] = "stdio"
        var env = (entry["env"] as? [String: String]) ?? [:]
        env["SSH_AUTH_SOCK"] = "${env:SSH_AUTH_SOCK}"
        entry["env"] = env
        return json(["mcpServers": [name: entry]], pretty: true)
    }

    var stdio: String { json(launcher, pretty: true) }

    private var launcher: [String: Any] {
        var entry: [String: Any] = ["command": command, "args": arguments]
        if let inventoryPath { entry["env"] = ["RYSSH_HOME": inventoryPath] }
        return entry
    }

    private func json(_ value: Any, pretty: Bool = false) -> String {
        var options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
