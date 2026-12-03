import Foundation

enum MCPClient: String, CaseIterable, Identifiable {
    case codex = "Codex"
    case cursor = "Cursor"
    case vscode = "VS Code / GitHub Copilot"
    case vscodeLocal = "VS Code Local"
    case claudeCode = "Claude Code"
    case windsurf = "Windsurf / Devin Desktop"
    case jetbrains = "JetBrains AI Assistant"
    case zed = "Zed"
    case trae = "TRAE"
    case codeBuddy = "腾讯 CodeBuddy IDE"
    case qoder = "Qoder"
    case antigravity = "Google Antigravity"
    case gemini = "Gemini Code Assist"
    case openCode = "OpenCode 2"
    case kiro = "Kiro"
    case cline = "Cline"
    case continueDev = "Continue"
    case other = "其他客户端"

    var id: Self { self }
    var format: String { self == .codex ? "TOML" : "JSON" }

    var guide: (instruction: String, documentation: URL?) {
        let instruction: String
        let link: String
        switch self {
        case .codex:
            instruction = "将下方配置合并到 ~/.codex/config.toml，重新打开 Codex。也可以在设置的「MCP 服务器」中手动填写 STDIO 启动参数。"
            link = "https://developers.openai.com/codex/mcp/"
        case .cursor:
            instruction = "将配置合并到 ~/.cursor/mcp.json，或合并到当前项目的 .cursor/mcp.json。在 MCP 设置中启用 RySSH。"
            link = "https://cursor.com/docs/mcp"
        case .vscode:
            instruction = "将配置合并到 ~/.copilot/mcp-config.json。如果设置了 COPILOT_HOME，请使用该目录中的 mcp-config.json。在本机 VS Code 的 Copilot 会话中使用。"
            link = "https://code.visualstudio.com/docs/agents/reference/mcp-configuration"
        case .vscodeLocal:
            instruction = "使用 Local 模式或旧版 VS Code 时，将配置合并到当前项目的 .vscode/mcp.json，在 MCP 服务器列表中启动 RySSH。"
            link = "https://code.visualstudio.com/docs/agents/reference/mcp-configuration"
        case .claudeCode:
            instruction = "将配置合并到项目根目录的 .mcp.json。在该项目中打开 Claude Code，确认启用服务器后，输入 /mcp 查看连接状态。"
            link = "https://code.claude.com/docs/en/mcp"
        case .windsurf:
            instruction = "在 Cascade 的 MCP 设置中点 Open MCP config file，合并配置并刷新。在 Devin Local 中，从 Customize → MCPs → This computer 打开配置文件。"
            link = "https://docs.devin.ai/windsurf/plugins/cascade/mcp"
        case .jetbrains:
            instruction = "在设置中打开 Tools → AI Assistant → Model Context Protocol (MCP)。点 +，选择 STDIO，粘贴配置并点 Apply。"
            link = "https://www.jetbrains.com/help/ai-assistant/mcp.html"
        case .zed:
            instruction = "在命令面板运行 zed: open settings file，将配置合并到设置文件。可在 Settings → AI → MCP Servers 查看连接状态。"
            link = "https://zed.dev/docs/ai/mcp"
        case .trae:
            instruction = "在设置中打开 MCP，选择「添加 → 手动添加 → 原始配置（JSON）」，粘贴配置并保存。"
            link = "https://docs.trae.cn/ide_add-mcp-servers"
        case .codeBuddy:
            instruction = "在 CodeBuddy IDE 打开「我的 MCP → 配置 MCP」，将配置合并到打开的 JSON 文件中。"
            link = "https://www.codebuddy.cn/docs/ide/User-guide/MCP"
        case .qoder:
            instruction = "在 Qoder 设置中选择 MCP，点 + 添加服务器，粘贴配置并保存。"
            link = "https://docs.qoder.com/user-guide/chat/model-context-protocol"
        case .antigravity:
            instruction = "在 Agent 面板点 … → MCP Servers → Manage MCP Servers → View raw config，将配置合并到打开的文件并刷新。"
            link = "https://antigravity.google/docs/mcp"
        case .gemini:
            instruction = "在本机 VS Code 使用 Gemini Code Assist 时，将配置合并到 ~/.gemini/settings.json，再打开 Agent 模式。"
            link = "https://docs.cloud.google.com/gemini/docs/codeassist/use-agentic-chat-pair-programmer"
        case .openCode:
            instruction = "将配置合并到项目的 opencode.jsonc，在 OpenCode 2 中输入 /mcps 查看连接状态。"
            link = "https://opencode.ai/docs/mcp-servers/"
        case .kiro:
            instruction = "将配置合并到 ~/.kiro/settings/mcp.json。仅当前项目使用时，可选择项目内的 .kiro/settings/mcp.json。保存后查看 MCP 状态。"
            link = "https://kiro.dev/docs/mcp/configuration/"
        case .cline:
            instruction = "在 Cline 面板打开 MCP Servers → Configure → Configure MCP Servers，将配置合并到打开的 JSON 文件中。"
            link = "https://docs.cline.bot/mcp/mcp-overview"
        case .continueDev:
            instruction = "在项目目录下创建 .continue/mcpServers/ryssh.json，将下方配置粘贴进去并保存，在 Continue 的 Agent 模式中使用。"
            link = "https://docs.continue.dev/customize/deep-dives/mcp"
        case .other:
            return ("在支持本地 STDIO 的客户端添加服务器，名称填写 ryssh-inventory。按客户端要求粘贴启动配置或逐项填写。", nil)
        }
        return (instruction, URL(string: link))
    }
}

struct MCPConnectionSettings {
    let name = "ryssh-inventory"
    let command: String
    let cli: String
    let inventoryPath: String?

    init(command: String, cli: String, inventoryPath: String? = nil) {
        self.command = command
        self.cli = cli
        self.inventoryPath = inventoryPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.path }
    }

    var arguments: [String] { [cli, "mcp", "--all-hosts"] }

    func configuration(for client: MCPClient) -> String {
        if client == .codex {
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

        var entry: [String: Any] = ["command": command, "args": arguments]
        var env: [String: String] = [:]
        if let inventoryPath { env["RYSSH_HOME"] = inventoryPath }
        if client == .openCode {
            var local: [String: Any] = ["type": "local", "command": [command] + arguments]
            if !env.isEmpty { local["environment"] = env }
            return json(["mcp": ["servers": [name: local]]], pretty: true)
        }
        var section = "mcpServers"
        switch client {
        case .cursor, .vscodeLocal:
            entry["type"] = "stdio"
            env["SSH_AUTH_SOCK"] = "${env:SSH_AUTH_SOCK}"
            if client == .vscodeLocal { section = "servers" }
        case .vscode:
            entry["type"] = "stdio"
            entry["tools"] = ["*"]
            env["SSH_AUTH_SOCK"] = "${SSH_AUTH_SOCK:-}"
        case .zed:
            section = "context_servers"
        case .trae where command.contains(where: \.isWhitespace):
            // TRAE requires a space-free command. env starts the absolute
            // executable from one argv element, including paths with spaces.
            entry["command"] = "/usr/bin/env"
            entry["args"] = [command] + arguments
        default:
            break
        }
        if !env.isEmpty { entry["env"] = env }
        if client == .other { return json(entry, pretty: true) }
        return json([section: [name: entry]], pretty: true)
    }

    private func json(_ value: Any, pretty: Bool = false) -> String {
        var options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
