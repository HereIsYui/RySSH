import SwiftUI

struct RySSHSettingsView: View {
    private enum Tool: String, Identifiable {
        case assistant, model
        var id: Self { self }
    }

    private enum LoginPage { case unopened, visible, hidden }

    @Binding var requestedPasteLabel: String?
    @State private var logins = LoginPage.unopened
    @State private var batchPasteLabel: String?
    @State private var tool: Tool?

    var body: some View {
        ZStack {
            if logins == .visible {
                Color.clear.frame(width: 680, height: 520)
            } else {
                VStack(spacing: 0) {
                    settingsRow("批量配置登录", icon: "key", detail: "为多台服务器匹配私钥或配置共用密码") {
                        logins = .visible
                    }
                    Divider()
                    settingsRow("AI 命令助手", icon: "sparkles", detail: "用自然语言生成并复制终端命令") {
                        tool = .assistant
                    }
                    Divider()
                    settingsRow("AI 模型设置", icon: "slider.horizontal.3", detail: "选择模型服务，管理 API 密钥") {
                        tool = .model
                    }
                }
                .deskCard().padding(20)
                .frame(width: 480)
            }
        }
        .overlay {
            // Keep staged keys and active batch operations alive while the
            // user visits another section of this settings window.
            if logins != .unopened {
                VStack(spacing: 0) {
                    HStack {
                        Button { logins = .hidden } label: {
                            Label("返回设置", systemImage: "chevron.left")
                        }
                        .buttonStyle(.link)
                        Spacer()
                    }
                    .padding(.horizontal, 24).padding(.top, 14)
                    BatchLoginPane(requestedPasteLabel: $batchPasteLabel)
                }
                .opacity(logins == .visible ? 1 : 0)
                .disabled(logins != .visible)
                .allowsHitTesting(logins == .visible)
                .accessibilityHidden(logins != .visible)
            }
        }
        .background(DeskPalette.canvas)
        .tint(DeskPalette.accent)
        .onChange(of: requestedPasteLabel, initial: true) { _, _ in openRequestedLogin() }
        .sheet(item: $tool, onDismiss: openRequestedLogin) { tool in
            switch tool {
            case .assistant: TerminalAIAssistant()
            case .model: AIModelSettingsView()
            }
        }
        .onDisappear {
            logins = .unopened
            batchPasteLabel = nil
        }
    }

    private func openRequestedLogin() {
        guard let label = requestedPasteLabel, tool == nil else { return }
        logins = .visible
        batchPasteLabel = label
        requestedPasteLabel = nil
    }

    private func settingsRow(_ title: String, icon: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .frame(width: 34, height: 34)
                    .foregroundStyle(DeskPalette.accent)
                    .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).foregroundStyle(DeskPalette.ink)
                    Text(detail).font(.callout).foregroundStyle(DeskPalette.muted)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold()).foregroundStyle(DeskPalette.muted)
            }
            .padding(.horizontal, 16).frame(height: 66).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title).accessibilityHint(detail)
    }
}
