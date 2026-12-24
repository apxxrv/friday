import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FridayCore

/// Reads what is on screen at key-down for this dictation's cleanup prompt: the app, the text
/// around the cursor, and the names in the focused window. Runs off the main thread inside a hard
/// time budget, so a slow app costs context, never capture. A password field reads nothing.
enum ScreenReader {
    private static let budget: Duration = .milliseconds(80)
    private static let beforeUnits = 400
    private static let afterUnits = 200
    private static let maxWindowCharacters = 4_000
    private static let maxElements = 300
    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXChildrenAttribute,
    ]

    static func read() -> ScreenContext {
        let deadline = ContinuousClock.now + budget
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let focused = AccessibilityInserter.focusedElement(timeout: remaining(until: deadline)),
              !AccessibilityInserter.isSecure(focused)
        else { return ScreenContext() }
        var pid: pid_t = 0
        let app = AXUIElementGetPid(focused, &pid) == .success
            ? NSRunningApplication(processIdentifier: pid)?.localizedName : nil
        var before = "", after = ""
        if let selection = AccessibilityInserter.selectedRange(focused) {
            AXUIElementSetMessagingTimeout(focused, remaining(until: deadline))
            before = AccessibilityInserter.text(before: selection.location, in: focused, units: beforeUnits) ?? ""
            AXUIElementSetMessagingTimeout(focused, remaining(until: deadline))
            after = AccessibilityInserter.text(
                after: selection.location + selection.length, in: focused, units: afterUnits) ?? ""
        }
        let window = windowText(around: focused, deadline: deadline)
        return ScreenContext(app: app, before: before, after: after, names: ScreenNames.extract(window + [before, after]))
    }

    /// Strings of the focused window, breadth-first, until the character, element or time cap.
    /// Password fields are skipped, and so is the focused field's own value, read above in part.
    private static func windowText(around focused: AXUIElement, deadline: ContinuousClock.Instant) -> [String] {
        var ref: CFTypeRef?
        AXUIElementSetMessagingTimeout(focused, remaining(until: deadline))
        guard AXUIElementCopyAttributeValue(focused, kAXWindowAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID()
        else { return [] }
        var queue = [unsafeDowncast(ref, to: AXUIElement.self)]
        var next = 0, characters = 0
        var out: [String] = []
        while next < queue.count, next < maxElements, characters < maxWindowCharacters, ContinuousClock.now < deadline {
            let element = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(element, remaining(until: deadline))
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success,
                  let values = values as? [Any], values.count == 6
            else { continue }
            let secure = (values[0] as? String) == kAXSecureTextFieldSubrole
                || (values[1] as? String) == kAXSecureTextFieldSubrole
            if !secure {
                let own = CFEqual(element, focused)
                for i in 2 ... 4 where !(own && i == 2) {
                    guard let text = (values[i] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty, out.last != text, characters < maxWindowCharacters else { continue }
                    let kept = String(text.prefix(maxWindowCharacters - characters))
                    out.append(kept)
                    characters += kept.count
                }
            }
            if let children = values[5] as? [AXUIElement], queue.count < maxElements {
                queue += children.prefix(maxElements - queue.count)
            }
        }
        return out
    }

    private static func remaining(until deadline: ContinuousClock.Instant) -> Float {
        let left = deadline - ContinuousClock.now
        return max(0.001, Float(left.components.seconds) + Float(left.components.attoseconds) / 1e18)
    }
}
