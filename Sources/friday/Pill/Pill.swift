import AppKit
import FridayCore
import SwiftUI

/// The floating indicator. Owns the panel (created once), feeds events to the state
/// machine, and runs the one timer the machine asks for. Every call returns at once,
/// so dictation never waits on it.
@MainActor
final class Pill: ObservableObject {
    @Published private(set) var state: PillState = .idle
    /// Smoothed input level, 0...1. Read by the level bars on their own 30 Hz clock,
    /// so a new level alone redraws nothing.
    private(set) var level = 0.0

    private var machine = PillMachine()
    private var timer: Task<Void, Never>?
    private let panel = PillPanel()

    init() {
        let host = NSHostingView(rootView: PillView(pill: self))
        host.sizingOptions = []
        panel.contentView = host
        place()
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
    }

    func send(_ event: PillMachine.Event) {
        let before = machine.revision
        machine.handle(event)
        guard machine.revision != before else { return }
        timer?.cancel()
        timer = machine.timer.map { next in
            Task { [weak self] in
                guard (try? await Task.sleep(for: next.after)) != nil else { return }
                self?.send(next.event)
            }
        }
        // Follow the user to their screen only while collapsed, never mid-animation.
        if state == .idle { place() }
        if machine.state == .listening { level = 0 }
        state = machine.state
    }

    /// Raw RMS from the mic. Rises fast and falls slowly so the bars do not flicker.
    func hear(rms: Float) {
        let decibels = 20 * log10(max(Double(rms), 1e-6))
        let target = min(max((decibels + 50) / 35, 0), 1)
        level += (target - level) * (target > level ? 0.7 : 0.3)
    }

    /// Bottom center of the screen the mouse is on, flush with its bottom edge: the full
    /// frame, not the visible one, so the mark sits in the strip under the Dock.
    private func place() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        panel.setFrameOrigin(NSPoint(
            x: (screen.frame.midX - PillView.canvas.width / 2).rounded(), y: screen.frame.minY))
    }
}

/// Never takes focus or clicks, so the app being dictated into keeps both.
private final class PillPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(origin: .zero, size: PillView.canvas),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        // Above the Dock, full-screen apps and other always-on-top overlays.
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
