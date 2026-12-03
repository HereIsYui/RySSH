import AppKit
import SwiftUI

@MainActor
struct TerminalAIAssistant: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var settings: AIModelSettings
    @StateObject private var request = TerminalAIRequest()
    @State private var showSettings = false
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                DeskSectionHeader(title: "AI 命令助手")
                Spacer()
                Button(settings.configuration == nil ? "配置模型…" : "模型设置…") {
                    request.reset()
                    showSettings = true
                }
                .buttonStyle(DeskButtonStyle(primary: false))
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    destination
                    VStack(alignment: .leading, spacing: 8) {
                        Text("你的问题").font(.headline)
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: $request.question)
                                .scrollContentBackground(.hidden).autocorrectionDisabled()
                                .focused($editing).accessibilityLabel("你的问题")
                                .padding(5)
                            if request.question.isEmpty {
                                Text("例如，怎样查看占用内存最多的五个进程？")
                                    .foregroundStyle(DeskPalette.muted).padding(.leading, 10).padding(.top, 5)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .frame(height: 75).deskCard()
                        HStack(spacing: 8) {
                            if request.sending {
                                ProgressView().controlSize(.small)
                                Text("正在等待模型回复…").foregroundStyle(DeskPalette.muted)
                                Spacer()
                                Button("取消请求") { request.reset(to: .cancelled) }
                                    .buttonStyle(DeskButtonStyle(primary: false))
                            } else {
                                Text("只发送上方的问题。").foregroundStyle(DeskPalette.muted)
                                Spacer()
                                Button(submitTitle) { request.submit(using: settings) }
                                    .buttonStyle(DeskButtonStyle(primary: true)).keyboardShortcut(.return, modifiers: .command)
                                    .disabled(settings.configuration == nil || request.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .font(.callout)
                    }
                    result
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.bottom, 18)
            }
            Divider()
            HStack(spacing: 10) {
                if let notice = request.copyNotice {
                    Text(notice).font(.callout).foregroundStyle(DeskPalette.muted)
                }
                Spacer()
                Button("关闭") { request.reset(); dismiss() }
                    .buttonStyle(DeskButtonStyle(primary: false)).keyboardShortcut(.cancelAction)
                if case .answer(let reply) = request.phase, reply.command != nil {
                    Button { request.copy(to: .general) } label: { Label("复制命令", systemImage: "doc.on.doc") }
                        .buttonStyle(DeskButtonStyle(primary: true))
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 12).background(DeskPalette.panel)
        }
        .frame(width: 540, height: 495)
        .background(DeskPalette.canvas).tint(DeskPalette.accent)
        .sheet(isPresented: $showSettings) { AIModelSettingsView().environmentObject(settings) }
        .onAppear { editing = true }
        .onReceive(settings.$configuration.dropFirst()) { _ in request.reset() }
        .onDisappear { request.reset() }
    }

    @ViewBuilder private var destination: some View {
        if let configuration = settings.configuration {
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("发送到").font(.caption).foregroundStyle(DeskPalette.muted)
                    Text(authority(configuration.baseURL)).font(.headline).textSelection(.enabled)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 4) {
                    Text("模型").font(.caption).foregroundStyle(DeskPalette.muted)
                    Text(configuration.model).font(.headline).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12).deskCard()
        } else {
            Label("先配置模型的服务地址和名称，再发送问题。", systemImage: "slider.horizontal.3")
                .font(.callout).foregroundStyle(DeskPalette.muted)
        }
    }

    private func authority(_ url: URL) -> String {
        guard let host = url.host else { return "未知地址" }
        let name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return name + (url.port.map { ":\($0)" } ?? "")
    }

    private var submitTitle: String {
        switch request.phase {
        case .failed, .cancelled: return "重试"
        case .answer: return "重新生成"
        default: return "发送问题"
        }
    }

    @ViewBuilder private var result: some View {
        switch request.phase {
        case .idle, .loading, .inspection, .execution: EmptyView()
        case .cancelled:
            Text("请求已取消。").font(.callout).foregroundStyle(DeskPalette.muted)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.callout).foregroundStyle(.red).textSelection(.enabled)
        case .answer(let reply):
            VStack(alignment: .leading, spacing: 10) {
                Text(reply.command == nil ? "模型需要更多信息" : "建议命令").font(.headline)
                if let command = reply.command {
                    Text(verbatim: command).font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .background(DeskPalette.inset, in: RoundedRectangle(cornerRadius: 8))
                }
                Text(verbatim: reply.explanation).font(.callout).textSelection(.enabled)
                if reply.command == nil {
                    Text("可在上方补充细节后重新发送。").font(.callout).foregroundStyle(DeskPalette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(14).deskCard()
        }
    }
}
