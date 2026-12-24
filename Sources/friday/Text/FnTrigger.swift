import ApplicationServices
import Foundation
import os

private let log = Logger(subsystem: "com.friday.app", category: "trigger")

enum FnEvent: Sendable {
    /// Fn held alone for 90 ms: start dictating.
    case holdBegan
    case holdEnded
    /// Two quick taps of Fn alone: fix the selected text.
    case doubleTap
}

/// Watches the Fn (Globe) key with a listen-only event tap, which never delays or
/// swallows the user's input. Needs "Press Globe key → Do Nothing" in System Settings.
final class FnTrigger: @unchecked Sendable {
    /// Owns every mutable property; the tap thread only forwards raw flags here.
    private let queue = DispatchQueue(label: "com.friday.fn", qos: .userInteractive)
    private let onEvent: @MainActor @Sendable (FnEvent) -> Void
    private var tap: CFMachPort?
    private var down = false
    private var holding = false
    private var generation = 0
    /// The second press of a double tap; it never becomes a hold.
    private var secondTap = false
    private var pressedAt = ContinuousClock.now
    /// When the last short tap ended; nil once anything else happens in between.
    private var tapEndedAt: ContinuousClock.Instant?

    private static let holdDelay: DispatchTimeInterval = .milliseconds(90)
    /// A press shorter than this counts as a tap, even if it briefly started a hold.
    private static let tapLength: Duration = .milliseconds(250)
    private static let doubleTapWindow: Duration = .milliseconds(300)
    private static let fnKeyCode: Int64 = 63
    /// macOS sends this key press after every short Fn tap; it is not the user typing.
    private static let globeKeyCode: Int64 = 179
    private static let otherModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    init(onEvent: @escaping @MainActor @Sendable (FnEvent) -> Void) {
        self.onEvent = onEvent
    }

    /// Creating a tap fails until Accessibility is granted, so this polls for the grant
    /// rather than asking for a relaunch.
    func start() {
        queue.async { self.installWhenTrusted() }
    }

    private func installWhenTrusted() {
        guard tap == nil else { return }
        guard AXIsProcessTrusted(), install() else {
            queue.asyncAfter(deadline: .now() + 1) { self.installWhenTrusted() }
            return
        }
        log.info("fn trigger ready")
    }

    private func install() -> Bool {
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue) | CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        nonisolated(unsafe) let unsafeSource = source
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), unsafeSource, .commonModes)
            CFRunLoopRun()
        }
        thread.name = "com.friday.fn.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    /// No captures and no actor isolation, so it is safe on the tap's own thread.
    private static let callback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let trigger = Unmanaged<FnTrigger>.fromOpaque(userInfo).takeUnretainedValue()
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        trigger.queue.async { trigger.handle(type, keyCode: keyCode, flags: flags) }
        return Unmanaged.passUnretained(event)
    }

    private func handle(_ type: CGEventType, keyCode: Int64, flags: CGEventFlags) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .keyDown where keyCode == Self.globeKeyCode:
            break
        case .keyDown:
            tapEndedAt = nil
            if down, !holding { cancelPress() }
        case .flagsChanged where keyCode == Self.fnKeyCode:
            let fnDown = flags.contains(.maskSecondaryFn)
            if fnDown, !down, flags.intersection(Self.otherModifiers).isEmpty {
                press()
            } else if !fnDown, down {
                release()
            }
        case .flagsChanged:
            // Fn used as a modifier for another key is not a dictation.
            tapEndedAt = nil
            if down, !holding { cancelPress() }
        default:
            break
        }
    }

    private func press() {
        down = true
        generation &+= 1
        if let ended = tapEndedAt, .now - ended <= Self.doubleTapWindow {
            tapEndedAt = nil
            secondTap = true
            emit(.doubleTap)
            return
        }
        pressedAt = .now
        let token = generation
        queue.asyncAfter(deadline: .now() + Self.holdDelay) {
            guard self.down, self.generation == token else { return }
            // A delayed release can sit behind this timer; the physical key state decides.
            guard CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn) else { return }
            self.holding = true
            self.emit(.holdBegan)
        }
    }

    private func release() {
        down = false
        generation &+= 1
        if secondTap {
            secondTap = false
            return
        }
        if holding {
            holding = false
            emit(.holdEnded)
        }
        tapEndedAt = .now - pressedAt < Self.tapLength ? .now : nil
    }

    private func cancelPress() {
        down = false
        secondTap = false
        tapEndedAt = nil
        generation &+= 1
    }

    private func emit(_ event: FnEvent) {
        let onEvent = onEvent
        // The main queue keeps begin/end in order; unstructured tasks do not promise that.
        DispatchQueue.main.async { MainActor.assumeIsolated { onEvent(event) } }
    }
}
