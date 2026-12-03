import AppKit
import SwiftUI

@MainActor
private final class IdentityPasteDraft: ObservableObject {
    @Published private(set) var prepared: PastedIdentity?
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    private var generation = 0

    func read(from pasteboard: NSPasteboard) {
        clear()
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            error = "剪贴板中没有纯文本。请先复制完整的私钥，再重新粘贴。"
            return
        }
        let current = generation
        checking = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try PastedIdentity.prepare(text) }
            }.value
            guard generation == current else {
                if case let .success(file) = result { file.discard() }
                return
            }
            checking = false
            switch result {
            case .success(let file): prepared = file
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func take() -> PastedIdentity? {
        let file = prepared
        prepared = nil
        return file
    }

    func clear() {
        generation += 1
        prepared?.discard()
        prepared = nil
        checking = false
        error = nil
    }
}

@MainActor
struct PasteIdentitySheet: View {
    let target: String
    let onPrepared: (PastedIdentity) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft = IdentityPasteDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeskSectionHeader(title: "粘贴私钥", subtitle: target)
                .padding(.horizontal, 24).padding(.top, 22)
            VStack(alignment: .leading, spacing: 12) {
                Text("复制完整的 OpenSSH 或 PEM 私钥，包含第一行和最后一行。")
                    .font(.callout)
                HStack(spacing: 10) {
                    if draft.checking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: draft.prepared == nil ? "doc.on.clipboard" : "checkmark.circle.fill")
                            .foregroundStyle(DeskPalette.accent)
                    }
                    Text(draft.checking ? "正在检查私钥格式…" : (draft.prepared == nil ? "等待粘贴" : "已接收私钥"))
                        .font(.headline)
                    Spacer()
                    Button(draft.prepared == nil ? "从剪贴板粘贴" : "重新粘贴") {
                        draft.read(from: .general)
                    }
                    .buttonStyle(DeskButtonStyle(primary: false))
                    .keyboardShortcut("v", modifiers: .command)
                    .disabled(draft.checking)
                }
                .padding(15).deskCard()
                if let error = draft.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.red)
                }
                Text("RySSH 会把私钥保存在仅当前用户可读写的本机文件中。保存对应的登录配置后生效。")
                    .font(.callout).foregroundStyle(DeskPalette.muted)
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
            Divider()
            HStack(spacing: 8) {
                Spacer()
                Button("取消") { draft.clear(); dismiss() }
                    .buttonStyle(DeskButtonStyle(primary: false)).keyboardShortcut(.cancelAction)
                Button("使用此私钥") {
                    guard let file = draft.take() else { return }
                    onPrepared(file)
                    dismiss()
                }
                .buttonStyle(DeskButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                .disabled(draft.prepared == nil)
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            .background(DeskPalette.panel)
        }
        .frame(width: 460).fixedSize(horizontal: false, vertical: true)
        .background(DeskPalette.canvas)
        .onDisappear { draft.clear() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in draft.clear() }
    }
}
