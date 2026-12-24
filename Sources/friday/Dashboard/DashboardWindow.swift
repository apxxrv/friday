import AppKit
import SwiftUI

/// The one dashboard window, made the first time it is needed and kept.
@MainActor
final class DashboardWindow: NSObject, NSWindowDelegate {
    private let model: DashboardModel
    private let pill: Pill
    private var window: NSWindow?

    init(model: DashboardModel, pill: Pill) {
        self.model = model
        self.pill = pill
    }

    func show() {
        let window = window ?? make()
        self.window = window
        model.appear()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { model.disappear() }

    private func make() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Friday"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 520, height: 480)
        window.contentView = NSHostingView(rootView: DashboardView(model: model, pill: pill))
        window.center()
        window.setFrameAutosaveName("dashboard")
        window.delegate = self
        return window
    }
}
