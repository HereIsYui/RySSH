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
    @Published private var exit: (message: String, clean: Bool)?
    @Published private(set) var entries = [Entry(text: Phase.connecting.status)]

    // SwiftTerm can report process exit before the PTY delivers the last
    // diagnostics. Prefer a specific failure, even when it arrives later.
    var ended: String? { exit.map { failure ?? $0.message } }
    var shortStatus: String {
        if failure != nil { return "已断开" }
        if let exit { return exit.clean ? "已结束" : "已断开" }
        return phase == .ready ? "已连接" : phase.label
    }

    var status: String { failure ?? waitingFor ?? phase.status }

    var connectionColor: Color {
        if ended != nil || failure != nil { return TerminalTheme.offline }
        return phase == .ready ? TerminalTheme.live : TerminalTheme.waiting
    }

    var connectionLabel: String {
        if let ended { return ended }
        if let failure { return failure }
        return phase == .ready ? shortStatus : status
    }

    func reset() {
        exit = nil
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
        case "host_key_verified" where ended == nil: append("已核对服务器指纹。")
        case "legacy_key_exchange" where ended == nil: append("本次 SSH 连接使用传统的密钥交换算法。")
        case "ready": advance(to: .ready)
        case "target_changed": fail("服务器连接资料已更改，请从服务器列表重新打开。")
        case "dns_error": fail("无法解析服务器地址。")
        case "connection_refused": fail("服务器拒绝连接。请检查 SSH 端口。")
        case "timeout": fail("连接超时。请检查网络和 SSH 端口。")
        case "server_unresponsive": fail("服务器持续未回应 SSH 保活消息。请检查网络后重新连接。")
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
        guard ended == nil, phase != .ready, failure == nil else { return }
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

    func end(_ message: String, clean: Bool = false) {
        guard ended == nil else { return }
        // Retain .ready on exit so the scrollback stays in place.
        exit = (message, clean)
        waitingFor = nil
        if failure == nil { append(message) }
    }

    private func wait(_ message: String) {
        waitingFor = message
        append(message)
    }

    private func advance(to next: Phase) {
        guard failure == nil, next.rawValue > phase.rawValue else { return }
        if ended != nil {
            // A short session can exit before even its ready marker is read.
            // Reveal its transcript without making the session interactive.
            if next == .ready { phase = next }
            return
        }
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
    let onClose: (() -> Void)?
    let onRetry: () -> Void
    let onVerify: () -> Void
    @State private var logs = false

    private var ended: Bool { progress.ended != nil }
    private var interrupted: Bool { ended || progress.failure != nil }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Image(systemName: "terminal")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(TerminalTheme.accent)
                        .frame(width: 54, height: 54)
                        .background(TerminalTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
                        .accessibilityHidden(true)
                    Text(title).font(.system(size: 22, weight: .semibold))
                        .lineLimit(2).truncationMode(.middle).help(title)
                        .padding(.top, 15).accessibilityAddTraits(.isHeader)
                    Text(endpoint).font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(TerminalTheme.muted).lineLimit(1).truncationMode(.middle)
                        .help(endpoint).padding(.top, 6)
                    stages.padding(.vertical, 32)
                    HStack(spacing: 8) {
                        if interrupted {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(TerminalTheme.offline)
                        } else if progress.waitingFor != nil {
                            Image(systemName: "info.circle").foregroundStyle(TerminalTheme.waiting)
                        } else {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        }
                        Text(progress.connectionLabel)
                            .font(.system(size: 13, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    HStack(spacing: 10) {
                        if let onClose {
                            Button(ended ? "关闭标签" : "取消连接", action: onClose)
                        }
                        Button { logs.toggle() } label: {
                            Label(logs ? "收起日志" : "查看日志", systemImage: "list.bullet.rectangle")
                        }
                        if ended {
                            Button("核对指纹", action: onVerify).help("核对服务器指纹并连接")
                            Button("重新连接", action: onRetry)
                                .buttonStyle(DeskButtonStyle(primary: true))
                        }
                    }
                    .buttonStyle(DeskButtonStyle()).padding(.top, 26)
                    if logs { SSHConnectionLog(entries: progress.entries).padding(.top, 18) }
                }
                .foregroundStyle(TerminalTheme.ink)
                .frame(maxWidth: 510)
                .padding(.vertical, 26)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background(TerminalTheme.canvas)
    }

    private var stages: some View {
        HStack(spacing: 0) {
            ForEach(SSHConnectionProgress.Phase.allCases.dropLast()) { stage in
                let completed = stage.rawValue < progress.phase.rawValue
                let current = stage == progress.phase
                let tint = completed ? TerminalTheme.live : current
                    ? (interrupted ? TerminalTheme.offline : TerminalTheme.accent) : TerminalTheme.muted
                VStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Rectangle().fill(completed || current ? TerminalTheme.live.opacity(0.6) : TerminalTheme.line)
                            .frame(height: 2).opacity(stage == .connecting ? 0 : 1)
                        Image(systemName: completed ? "checkmark" : current && interrupted ? "xmark" : stage.icon)
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .background(tint.opacity(current || completed ? 0.15 : 0.06), in: Circle())
                            .overlay { Circle().strokeBorder(tint.opacity(current ? 0.9 : 0.25)) }
                        Rectangle().fill(completed ? TerminalTheme.live.opacity(0.6) : TerminalTheme.line)
                            .frame(height: 2).opacity(stage == .starting ? 0 : 1)
                    }
                    .accessibilityHidden(true)
                    Text(stage.label).font(.system(size: 12, weight: current ? .semibold : .medium))
                        .accessibilityValue(completed ? "完成" : current ? (interrupted ? "已中断" : "当前步骤") : "待进行")
                }
                .foregroundStyle(tint)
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
