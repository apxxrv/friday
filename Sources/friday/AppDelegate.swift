import AppKit
import SwiftUI

/// Friday lives in the pill and the menu bar. Opening the app shows the dashboard.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let pill = Pill()
    private lazy var dictation = Dictation(pill: pill)
    private lazy var model = DashboardModel(dictation: dictation)
    private lazy var dashboard = DashboardWindow(model: model, pill: pill)
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies would both hear Fn and type everything twice.
        let copies = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        if let other = copies.first(where: { $0 != .current }) {
            other.activate()
            NSApp.terminate(nil)
            return
        }
        NSApp.mainMenu = mainMenu()
        addStatusItem()
        dashboard.show()
        Task { await dictation.start() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        dashboard.show()
        return false
    }

    /// The speakers must not stay silent if Friday quits mid-dictation.
    func applicationWillTerminate(_ notification: Notification) {
        dictation.stop()
    }

    @objc private func openDashboard() { dashboard.show() }

    private func addStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Friday")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Friday", action: #selector(openDashboard), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Friday", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    /// Never drawn for a menu bar app, but its shortcuts are what make ⌘V and ⌘W work in the dashboard.
    private func mainMenu() -> NSMenu {
        let app = NSMenu(), edit = NSMenu(title: "Edit"), window = NSMenu(title: "Window")
        app.addItem(withTitle: "Quit Friday", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize), keyEquivalent: "m")
        let main = NSMenu()
        for submenu in [app, edit, window] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        return main
    }
}
