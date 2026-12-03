import AppKit

// These windows are never ordered onto the screen. The test controls the
// AppKit relationships and substitutes the panel's begin/end callbacks.
private final class PanelHost: NSWindow {
    weak var parentHost: NSWindow?
    weak var shownSheet: NSWindow?
    override var isVisible: Bool { true }
    override var sheetParent: NSWindow? { parentHost }
    override var attachedSheet: NSWindow? { shownSheet }
}

private final class Anchor: NSView {
    weak var host: NSWindow?
    override var window: NSWindow? { host }
}

@main
struct PanelFixture {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        func window() -> PanelHost {
            PanelHost(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        }
        let document = window(), editor = window()
        document.shownSheet = editor
        editor.parentHost = document
        let view = Anchor(), editorView = Anchor()
        view.host = document
        editorView.host = editor
        let origin = NativePanels(), other = NativePanels()
        origin.anchor = view
        other.anchor = editorView
        var end: ((NSApplication.ModalResponse) -> Void)?
        var replies: [NSApplication.ModalResponse] = []
        var cancellations = 0
        origin.present(cancel: { cancellations += 1 }, begin: { owner, finish in
            precondition(owner === editor)
            end = finish
        }, finish: { replies.append($0) })
        other.present(cancel: {}, begin: { _, _ in fatalError("Duplicate panel") },
                      finish: { replies.append($0) })
        origin.detach(view)
        end?(.OK) // A late AppKit completion cannot confirm a dismissed editor.
        precondition(cancellations == 1 && replies == [.cancel, .cancel])
        other.present(cancel: {}, begin: { owner, finish in
            precondition(owner === editor)
            finish(.OK)
        }, finish: { replies.append($0) })
        precondition(replies == [.cancel, .cancel, .OK])
        other.detach(editorView)
        other.present(cancel: {}, begin: { _, _ in fatalError("No host window") },
                      finish: { precondition($0 == .cancel) })
    }
}
