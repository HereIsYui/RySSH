import AppKit
import SwiftUI

struct MCPConnectionPane: View {
    @Environment(\.dismiss) private var dismiss
    @State private var client = MCPClient.codex
    @State private var useVSCodeLocal = false
    @State private var showParameters = false
    @State private var copied: String?
    @State private var settings: MCPConnectionSettings?
    @State private var failure: String?

    private var preset: MCPClient { client == .vscode && useVSCodeLocal ? .vscodeLocal : client }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeskSectionHeader(title: "MCP 连接", subtitle: "将本机的服务器清单接入 AI 编辑器")
                .padding(.horizontal, 24).padding(.top, 22)
            if let settings {
                HStack {
                    Picker("AI 编辑器", selection: $client) {
                        ForEach(MCPClient.allCases.filter { $0 != .vscodeLocal }) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu).fixedSize()
                    Spacer()
                    if let url = preset.guide.documentation {
                        Link("官方配置说明", destination: url).font(.callout)
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 14)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 12) {
                            if client == .vscode {
                                Picker("会话模式", selection: $useVSCodeLocal) {
                                    Text("Copilot").tag(false)
                                    Text("Local（旧版）").tag(true)
                                }
                                .pickerStyle(.segmented).fixedSize().accessibilityLabel("VS Code 会话模式")
                            }
                            Text(preset.guide.instruction)
                                .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            HStack {
                                Text("启动配置").font(.headline)
                                Spacer()
                                copyButton("复制 " + preset.format, value: settings.configuration(for: preset), primary: true)
                            }
                            codePreview(settings.configuration(for: preset))
                            if client == .other || client == .codex {
                                DisclosureGroup("手动填写启动参数", isExpanded: $showParameters) {
                                    VStack(alignment: .leading, spacing: 7) {
                                        parameter("名称", value: settings.name)
                                        parameter("命令", value: settings.command)
                                        parameter("参数（每行一项）", value: settings.arguments.joined(separator: "\n"))
                                        if let path = settings.inventoryPath { parameter("环境变量 RYSSH_HOME", value: path) }
                                    }
                                    .padding(.top, 6)
                                }
                                .font(.callout)
                            }
                        }
                        .foregroundStyle(DeskPalette.ink)
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading).deskCard()
                        VStack(alignment: .leading, spacing: 5) {
                            Text("连接后试一试").font(.headline).foregroundStyle(DeskPalette.ink)
                            Text("在对话中输入「列出 RySSH 的服务器」，再指定主机名，例如「查一下商城测试机的磁盘使用率」。")
                            Text("此配置允许客户端访问清单中的全部主机、执行命令和传输文件。通过 SSH 代理登录时，客户端需能向本地服务器进程传入 SSH_AUTH_SOCK。")
                                .font(.caption)
                        }
                        .font(.callout).foregroundStyle(DeskPalette.muted)
                    }
                    .padding(.horizontal, 24).padding(.bottom, 16)
                }
                .id(preset)
            } else if let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red).padding(24)
                Spacer()
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(DeskButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24).padding(.vertical, 10)
            .background(DeskPalette.panel)
        }
        .frame(width: 600, height: 530)
        .background(DeskPalette.canvas).tint(DeskPalette.accent)
        .onChange(of: preset) { _, value in
            copied = nil
            showParameters = value == .other
        }
        .onAppear {
            do {
                let runtime = try CLIRuntime()
                settings = MCPConnectionSettings(command: runtime.node.path, cli: runtime.cli.path,
                                                 inventoryPath: ProcessInfo.processInfo.environment["RYSSH_HOME"])
            } catch { failure = error.localizedDescription }
        }
    }

    private func parameter(_ label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.caption).foregroundStyle(DeskPalette.muted)
                codePreview(value)
            }
            copyButton("复制" + label.components(separatedBy: "（")[0], value: value)
                .padding(.top, 14)
        }
    }

    private func codePreview(_ value: String) -> some View {
        Text(verbatim: value).font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(DeskPalette.inset, in: RoundedRectangle(cornerRadius: 6))
    }

    private func copyButton(_ label: String, value: String, primary: Bool = false) -> some View {
        Button(copied == label ? "已复制" : label) {
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(value, forType: .string) { copied = label }
        }
        .buttonStyle(DeskButtonStyle(primary: primary)).fixedSize()
    }
}
