import AppKit
import SwiftUI

/// Present from the window that contains the invoking SwiftUI view, including
/// an editor or wizard that is itself presented as a sheet.
@MainActor
final class NativePanels: ObservableObject {
    weak var anchor: NSView?
    private static var owners = Set<ObjectIdentifier>()
    private var activeID: UUID?
    private var cancelActive: (() -> Void)?

    func open(_ panel: NSOpenPanel, selected: @escaping ([URL]) -> Void) {
        present(cancel: { panel.cancel(nil) }, begin: { window, finish in
            panel.beginSheetModal(for: window, completionHandler: finish)
        }, finish: { response in
            if response == .OK { selected(panel.urls) }
        })
    }

    func choose(_ panel: NSOpenPanel, selected: @escaping (URL) -> Void) {
        open(panel) { urls in
            if let url = urls.first { selected(url) }
        }
    }

    func save(_ panel: NSSavePanel, selected: @escaping (URL) -> Void) {
        present(cancel: { panel.cancel(nil) }, begin: { window, finish in
            panel.beginSheetModal(for: window, completionHandler: finish)
        }, finish: { response in
            if response == .OK, let url = panel.url { selected(url) }
        })
    }

    func response(to alert: NSAlert) async -> NSApplication.ModalResponse {
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return .cancel }
            return await withCheckedContinuation { continuation in
                present(id: id, cancel: {
                    alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
                }, begin: { window, finish in
                    alert.beginSheetModal(for: window, completionHandler: finish)
                }, finish: { continuation.resume(returning: $0) })
            }
        } onCancel: {
            Task { @MainActor in
                if self.activeID == id { self.cancelActive?() }
            }
        }
    }

    func present(id: UUID = UUID(), cancel: @escaping () -> Void,
                         begin: (NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void,
                         finish: @escaping (NSApplication.ModalResponse) -> Void) {
        guard var owner = anchor?.window, owner.isVisible else { finish(.cancel); return }
        var document = owner
        while let parent = document.sheetParent { document = parent }
        let key = ObjectIdentifier(document)
        guard Self.owners.insert(key).inserted else { finish(.cancel); return }
        // SwiftUI can host the anchor in the document even while presenting
        // its content in a native sheet. A sheet queued on that document
        // would wait for the very editor whose button opened it to close.
        while let sheet = owner.attachedSheet { owner = sheet }
        activeID = id
        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard self.activeID == id else { return }
            self.activeID = nil
            self.cancelActive = nil
            Self.owners.remove(key)
            finish(response)
        }
        cancelActive = { cancel(); complete(.cancel) }
        begin(owner, complete)
    }

    func detach(_ view: NSView) {
        guard anchor === view else { return }
        anchor = nil
        cancelActive?()
    }
}

struct NativePanelAnchor: NSViewRepresentable {
    let panels: NativePanels

    func makeCoordinator() -> NativePanels { panels }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.setAccessibilityElement(false)
        panels.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { panels.anchor = view }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? { .zero }

    static func dismantleNSView(_ view: NSView, coordinator: NativePanels) {
        coordinator.detach(view)
    }
}
