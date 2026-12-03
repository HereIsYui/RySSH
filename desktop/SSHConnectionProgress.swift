import SwiftUI

@MainActor
final class SSHConnectionProgress: ObservableObject {
    enum Phase: Int, CaseIterable, Identifiable {
        case connecting, verifying, authenticating, starting, ready

        var id: Self { self }
        var label: String {
            switch self {
            case .connecting: "连接服务器"
            case .verifying: "核对指纹"
            case .authenticating: "身份验证"
            case .starting: "启动终端"
            case .ready: "终端已就绪"
            }
        }

        var icon: String {
            switch self {
            case .connecting: "network"
            case .verifying: "checkmark.shield"
            case .authenticating: "key"
            case .starting, .ready: "terminal"
            }
        }

        var status: String {
            switch self {
            case .connecting: "正在连接服务器…"
            case .verifying: "正在核对服务器指纹…"
            case .authenticating: "正在验证登录身份…"
            case .starting: "登录成功，正在启动终端…"
            case .ready: "连接成功，终端已就绪。"
            }
        }
    }

    struct Entry: Identifiable {
        let id = UUID()
        let time = Date()
        let text: String
    }

    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var waitingFor: String?
    @Published private(set) var failure: String?
    @Published private(set) var entries = [Entry(text: Phase.connecting.status)]

    var status: String { failure ?? waitingFor ?? phase.status }

    func reset() {
        phase = .connecting
        waitingFor = nil
        failure = nil
        entries = [Entry(text: phase.status)]
    }

    func receive(_ event: String) {
        switch event {
        case "connecting": advance(to: .connecting)
        case "verifying": advance(to: .verifying)
        case "authenticating": advance(to: .authenticating)
        case "starting": advance(to: .starting)
        case "host_key_verified": append("已核对服务器指纹。")
        case "legacy_key_exchange": append("本次 SSH 连接使用传统的密钥交换算法。")
        case "ready": advance(to: .ready)
        case "dns_error": fail("无法解析服务器地址。")
        case "connection_refused": fail("服务器拒绝连接。请检查 SSH 端口。")
        case "timeout": fail("连接超时。请检查网络和 SSH 端口。")
        case "unreachable": fail("网络无法到达服务器。")
        case "host_key_changed": fail("服务器指纹与本机记录不同。请先核对服务器的新指纹。")
        case "host_key_rejected": fail("服务器指纹未获信任。")
        case "auth_failed": fail("SSH 登录验证失败。请检查账号、密码或密钥。")
        case "session_failed": fail("身份验证通过，但服务器未能启动终端。")
        case "failed":
            if failure == nil { fail("SSH 连接中断。") }
        default: break
        }
    }

    func prompt(_ state: String) {
        guard phase != .ready, failure == nil else { return }
        switch state {
        case "trustRequired":
            advance(to: .verifying)
            wait("请核对服务器指纹。")
        case "authRequired":
            advance(to: .authenticating)
            wait("等待输入登录凭证。")
        case "resumed":
            if waitingFor != nil { append("已提交确认，继续连接。") }
            waitingFor = nil
        case "cancelled":
            fail("已取消连接。")
        default: break
        }
    }

    func end(_ message: String) {
        waitingFor = nil
        if failure == nil { append(message) }
    }

    private func wait(_ message: String) {
        waitingFor = message
        append(message)
    }

    private func advance(to next: Phase) {
        guard next.rawValue > phase.rawValue else { return }
        phase = next
        waitingFor = nil
        append(phase.status)
    }

    private func fail(_ message: String) {
        if failure == "已取消连接。" { return }
        failure = message
        waitingFor = nil
        append(message)
    }

    private func append(_ message: String) {
        guard entries.last?.text != message else { return }
        entries.append(Entry(text: message))
        if entries.count > 24 { entries.removeFirst() }
    }
}

struct SSHConnectionPanel: View {
    @ObservedObject var progress: SSHConnectionProgress
    let title: String
    let endpoint: String
    let ended: String?
    let onClose: (() -> Void)?
    let onRetry: () -> Void
    let onVerify: () -> Void
    @State private var logs = false

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "terminal")
                            .font(.system(size: 21, weight: .medium)).foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .background(DeskPalette.accentFill, in: RoundedRectangle(cornerRadius: 12))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(title).font(.system(size: 21, weight: .semibold))
                                .foregroundStyle(DeskPalette.ink).accessibilityAddTraits(.isHeader)
                            Text(endpoint).font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(DeskPalette.muted).lineLimit(1).truncationMode(.middle).help(endpoint)
                        }
                        Spacer(minLength: 12)
                        Button {
                            logs.toggle()
                        } label: {
                            Label(logs ? "收起日志" : "查看日志", systemImage: "list.bullet.rectangle")
                        }
                        .buttonStyle(DeskButtonStyle())
                    }
                    stages.padding(.vertical, 22)
                    Divider()
                    HStack(spacing: 9) {
                        if ended == nil && progress.failure == nil {
                            if progress.waitingFor == nil {
                                ProgressView().controlSize(.small).accessibilityHidden(true)
                            } else {
                                Image(systemName: "info.circle.fill").foregroundStyle(DeskPalette.accent)
                            }
                        } else {
                            Image(systemName: "exclamationmark.circle")
                                .foregroundStyle(DeskPalette.muted).accessibilityHidden(true)
                        }
                        Text(ended ?? progress.status)
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(DeskPalette.ink)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    .padding(.top, 17)
                    if logs { SSHConnectionLog(entries: progress.entries).padding(.top, 16) }
                    HStack(spacing: 8) {
                        if let onClose {
                            Button(ended == nil ? "取消连接" : "关闭标签", action: onClose)
                                .buttonStyle(DeskButtonStyle())
                        }
                        Spacer(minLength: 0)
                        if ended != nil {
                            Menu("连接选项") {
                                Button("核对指纹并连接", action: onVerify)
                            }
                            .fixedSize()
                            Button("重新连接", action: onRetry)
                                .buttonStyle(DeskButtonStyle(primary: true))
                        }
                    }
                    .padding(.top, 20)
                }
                .padding(26)
                .deskCard()
                .frame(maxWidth: 580)
                .padding(.horizontal, 26)
                .padding(.top, max(28, min(116, (geometry.size.height - 330) / 4)))
                .padding(.bottom, 26)
                .frame(maxWidth: .infinity)
            }
        }
        .background(DeskPalette.canvas)
    }

    private var stages: some View {
        HStack(spacing: 0) {
            ForEach(SSHConnectionProgress.Phase.allCases.dropLast()) { stage in
                let completed = stage.rawValue < progress.phase.rawValue
                let current = stage == progress.phase
                let highlighted = current || completed
                VStack(alignment: .leading, spacing: 8) {
                    Rectangle()
                        .fill(highlighted ? DeskPalette.accent : DeskPalette.line)
                        .frame(height: 2)
                        .padding(.trailing, 6)
                        .accessibilityHidden(true)
                    Label(stage.label, systemImage: completed ? "checkmark" : stage.icon)
                        .font(.system(size: 12, weight: current ? .semibold : .medium))
                        .foregroundStyle(current ? DeskPalette.accent : (completed ? DeskPalette.ink : DeskPalette.muted))
                        .lineLimit(1)
                        .accessibilityValue(completed ? "完成" : current ? (ended == nil ? "当前步骤" : "已中断") : "待进行")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("SSH 连接步骤")
    }
}

struct SSHConnectionLog: View {
    let entries: [SSHConnectionProgress.Entry]

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(entry.time, format: .dateTime.hour().minute().second())
                                .foregroundStyle(DeskPalette.muted)
                                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            Text(entry.text).font(.system(size: 12)).foregroundStyle(DeskPalette.ink)
                        }
                        .id(entry.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .textSelection(.enabled)
            }
            .onChange(of: entries.last?.id, initial: true) { _, id in
                if let id { scroll.scrollTo(id, anchor: .bottom) }
            }
        }
        .frame(height: 130)
        .background(DeskPalette.inset, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("SSH 连接日志")
    }
}
