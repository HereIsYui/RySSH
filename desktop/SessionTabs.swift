import SwiftUI

enum Page: Hashable {
    case library, group(String), files, session(UUID)
}

enum SessionKind { case ssh, sftp }

@MainActor
struct Session: Identifiable {
    let id = UUID()
    let host: Host
    let kind: SessionKind
    let verify: Bool
    let number: Int
    var origin: Page
    let progress = SSHConnectionProgress()

    var icon: String { kind == .ssh ? "terminal" : "folder" }
    var name: String { number > 1 ? "\(host.name) · \(number)" : host.name }
    var title: String { (kind == .ssh ? "SSH · " : "SFTP · ") + name }
}

struct SessionTabs: View {
    let sessions: [Session]
    @Binding var page: Page
    let workspacePage: Page
    let transferring: Set<UUID>
    let onClose: (Session) -> Void
    let onNew: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Button { page = workspacePage } label: {
                Label("工作区", systemImage: "sidebar.left").frame(height: 30)
            }
            .buttonStyle(TerminalButtonStyle(filled: page == workspacePage))
            .foregroundStyle(page == workspacePage ? TerminalTheme.ink : TerminalTheme.muted)
            .help("返回工作区")
            Rectangle().fill(TerminalTheme.line).frame(width: 1, height: 19)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(sessions) { session in
                            SessionTab(session: session, progress: session.progress,
                                       selected: page == .session(session.id), busy: transferring.contains(session.id),
                                       select: { page = .session(session.id) }, close: { onClose(session) })
                                .id(session.id)
                        }
                    }
                }
                .scrollIndicators(.never)
                .onChange(of: page, initial: true) { _, next in
                    if case .session(let id) = next { proxy.scrollTo(id) }
                }
            }
            Button(action: onNew) {
                Image(systemName: "plus").frame(width: 14, height: 28)
            }
            .buttonStyle(TerminalButtonStyle())
            .accessibilityLabel("新建连接").help("从服务器清单新建连接")
            Menu {
                ForEach(sessions) { session in
                    Button { page = .session(session.id) } label: {
                        Label(session.title, systemImage: page == .session(session.id) ? "checkmark" : session.icon)
                    }
                }
            } label: {
                Image(systemName: "chevron.down").frame(width: 23, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("所有会话").help("切换会话")
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(TerminalTheme.muted)
        .padding(.leading, 84).padding(.trailing, 14).frame(height: 46)
        .background(TerminalTheme.bar)
        .overlay(alignment: .bottom) { Rectangle().fill(TerminalTheme.line).frame(height: 1) }
        .environment(\.colorScheme, .dark)
    }
}

private struct SessionTab: View {
    let session: Session
    @ObservedObject var progress: SSHConnectionProgress
    let selected: Bool
    let busy: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    private var status: String {
        if session.kind == .sftp { return busy ? "传输中" : "文件浏览" }
        return progress.connectionLabel
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: 8) {
                    Image(systemName: session.icon).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(selected ? TerminalTheme.accent : TerminalTheme.muted)
                    Text(session.name).lineLimit(1).truncationMode(.middle)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? TerminalTheme.ink : TerminalTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if session.kind == .ssh {
                        Circle().fill(progress.connectionColor).frame(width: 6, height: 6)
                    }
                }
                .padding(.leading, 11).frame(height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.title).accessibilityValue(status)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(session.title + " · " + status)
            if busy {
                ProgressView().controlSize(.mini).frame(width: 28).help("传输中")
            } else {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TerminalTheme.muted)
                        .opacity(selected || hovering ? 1 : 0)
                }
                .buttonStyle(TerminalButtonStyle())
                .padding(.horizontal, 3)
                .accessibilityLabel("关闭 " + session.title).help("关闭此标签")
            }
        }
        .frame(width: 195, height: 32)
        .background(selected ? TerminalTheme.surface : Color.white.opacity(hovering ? 0.05 : 0),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? TerminalTheme.line : .clear).allowsHitTesting(false) }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
