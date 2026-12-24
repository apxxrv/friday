import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FridayCore
import os
import Synchronization

private let log = Logger(subsystem: "com.friday.app", category: "insert")

/// Puts finished text into the element focused at key-down: one Accessibility write,
/// then typed keystrokes, then the clipboard. Each step runs only when the one before
/// it provably did not land, so text appears exactly once.
actor AccessibilityInserter: TextInserter {
    private var target: AXUIElement?
    private let vocabulary: Vocabulary
    private let memory: InsertMemory
    private let corrections: CorrectionWatch

    private static let timeout: Float = 0.25
    private static let unitsPerKeystroke = 20
    /// Long documents make reading the whole value slow; past this, compare lengths instead.
    private static let maxComparedValue = 200_000
    /// Enough text before the cursor to see how the sentence there ends.
    private static let contextUnits = 64
    /// Text kept on each side of an insert to find it again when looking for the user's corrections.
    private static let correctionContextUnits = 200

    init(vocabulary: [String], memory: InsertMemory, corrections: CorrectionWatch) {
        self.vocabulary = Vocabulary(terms: vocabulary)
        self.memory = memory
        self.corrections = corrections
    }

    func captureTarget() async -> Bool {
        target = nil
        guard AXIsProcessTrusted(), let focused = Self.focusedElement() else {
            // Without an element to inspect, secure input is the only password signal.
            return !IsSecureEventInputEnabled()
        }
        if Self.isSecure(focused) { return false }
        target = focused
        return true
    }

    func insert(_ dictated: String) async -> InsertOutcome {
        guard !dictated.isEmpty else { return .inserted }
        let target = target
        self.target = nil
        let start = ContinuousClock.now
        // Spacing and case follow the text before the cursor, so every path delivers the same words.
        let selection = target.flatMap(Self.selectedRange)
        let preceding = target.flatMap { self.preceding(in: $0, selection: selection) }
        let full = TextShape.fit(dictated, after: preceding, vocabulary: vocabulary)
        // A list keeps its lines only in a field that holds several. Typed text is always one line:
        // a typed newline is a Return key, which sends the message in chat apps.
        let flat = TextShape.fit(TextShape.singleLine(dictated), after: preceding, vocabulary: vocabulary)
        let multiLine = target.map { Self.string($0, kAXRoleAttribute) == kAXTextAreaRole } ?? false
        let written = multiLine ? full : flat
        let outcome: InsertOutcome
        var delivered = written
        switch target.map({ Self.writeSelectedText(written, into: $0) }) ?? .refused {
        case let .landed(value):
            outcome = .inserted
            if let target, let value, let selection {
                watchForCorrection(in: target, value: value, at: selection.location, inserted: written)
            }
        case .unknown:
            // The app may still apply the write; typing now could duplicate it.
            outcome = Self.toClipboard(full)
            delivered = full
        case .refused:
            if await type(flat, expecting: target) {
                outcome = .typed
                delivered = flat
            } else {
                outcome = Self.toClipboard(full)
                delivered = full
            }
        }
        if let target, outcome != .clipboard {
            memory.remember(target, text: delivered, caret: selection.map { $0.location + delivered.utf16.count })
        } else {
            memory.forget()
        }
        log.notice("""
            insert \(String(describing: outcome), privacy: .public) \(delivered.utf16.count, privacy: .public) units \
            in \((ContinuousClock.now - start).ms, privacy: .public) ms
            """)
        return outcome
    }

    // MARK: - Fitting the text in

    /// Apps that hide the text before the cursor get the previous dictation as that text, but only
    /// when it went into this element and the cursor has not visibly moved since.
    private func preceding(in target: AXUIElement, selection: CFRange?) -> String? {
        selection.flatMap { Self.text(before: $0.location, in: target) }
            ?? memory.text(following: target, caret: selection?.location)
    }

    /// Hands the text around the insert to the correction watch, if the field shows it where it was written.
    private func watchForCorrection(in element: AXUIElement, value: String, at location: Int, inserted: String) {
        let units = Array(value.utf16), inserted16 = Array(inserted.utf16)
        let end = location + inserted16.count
        guard location >= 0, end <= units.count, Array(units[location ..< end]) == inserted16 else { return }
        let before = String(decoding: units[max(0, location - Self.correctionContextUnits) ..< location], as: UTF16.self)
        let after = String(decoding: units[end ..< min(units.count, end + Self.correctionContextUnits)], as: UTF16.self)
        corrections.watch(element, inserted: inserted, before: before, after: after)
    }

    /// The element's whole value, if it is a readable text field that is not a password field.
    static func readableValue(_ element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, timeout)
        if string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { return nil }
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let count = countRef as? Int, count > maxComparedValue {
            return nil
        }
        return string(element, kAXValueAttribute)
    }

    static func text(before location: Int, in element: AXUIElement, units: Int = contextUnits) -> String? {
        guard location >= 0 else { return nil }
        let start = max(0, location - units)
        if let text = string(in: element, range: CFRange(location: start, length: location - start)) { return text }
        // A readable value also guards against fields that report a caret but hold no text.
        guard let value = string(element, kAXValueAttribute), value.utf16.count >= location else { return nil }
        return String(decoding: value.utf16.dropFirst(start).prefix(location - start), as: UTF16.self)
    }

    static func text(after location: Int, in element: AXUIElement, units: Int) -> String? {
        guard location >= 0 else { return nil }
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let count = countRef as? Int {
            guard count > location else { return "" }
            if let text = string(in: element, range: CFRange(location: location, length: min(units, count - location))) {
                return text
            }
        }
        guard let value = string(element, kAXValueAttribute), value.utf16.count >= location else { return nil }
        return String(decoding: value.utf16.dropFirst(location).prefix(units), as: UTF16.self)
    }

    private static func string(in element: AXUIElement, range: CFRange) -> String? {
        var range = range
        var ref: CFTypeRef?
        guard let value = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(
                  element, kAXStringForRangeParameterizedAttribute as CFString, value, &ref) == .success
        else { return nil }
        return ref as? String
    }

    // MARK: - Accessibility write

    enum WriteResult {
        /// Carries the element's value after the write, when it could be read.
        case landed(String?)
        case refused, unknown
    }

    private struct Snapshot: Equatable {
        var value: String?
        var length: Int
        var selection: CFRange

        static func == (a: Snapshot, b: Snapshot) -> Bool {
            a.value == b.value && a.length == b.length
                && a.selection.location == b.selection.location && a.selection.length == b.selection.length
        }
    }

    /// Some apps return success and drop the text, others apply it a moment later, so
    /// the element is read before and after. An element that cannot be read back is
    /// never written: a write there could not be told apart from a dropped one.
    static func writeSelectedText(_ text: String, into element: AXUIElement) -> WriteResult {
        AXUIElementSetMessagingTimeout(element, Self.timeout)
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue, let before = Self.snapshot(element)
        else { return .refused }

        let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
        switch status {
        case .success, .cannotComplete, .failure:
            break
        default:
            log.info("ax write refused: \(status.rawValue, privacy: .public)")
            return .refused
        }
        for attempt in 0..<6 {
            if attempt > 0 { usleep(25_000) }
            guard let after = Self.snapshot(element) else { return .unknown }
            if after != before { return .landed(after.value) }
        }
        // Unchanged after 125 ms: a success the app dropped can be retyped safely;
        // a timeout cannot, since the app may still be busy applying it.
        return status == .success ? .refused : .unknown
    }

    private static func snapshot(_ element: AXUIElement) -> Snapshot? {
        guard let selection = selectedRange(element) else { return nil }
        var countRef: CFTypeRef?
        let counted = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef)
            == .success ? (countRef as? Int) : nil
        if let counted, counted > maxComparedValue {
            return Snapshot(value: nil, length: counted, selection: selection)
        }
        guard let value = string(element, kAXValueAttribute) else {
            return counted.map { Snapshot(value: nil, length: $0, selection: selection) }
        }
        return Snapshot(value: value, length: value.utf16.count, selection: selection)
    }

    // MARK: - Keystrokes

    /// Keystrokes go to whatever is focused now, so they are only sent when that is still
    /// the element captured at key-down and it plausibly takes text.
    private func type(_ text: String, expecting target: AXUIElement?) async -> Bool {
        // Without Accessibility, CGEvent.post fails silently; under secure input the
        // window server drops synthetic keys. Either way nothing would arrive.
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return false }
        let focused = Self.focusedElement()
        if let target, focused.map({ !CFEqual($0, target) }) ?? true { return false }
        if let focused, let role = Self.string(focused, kAXRoleAttribute), Self.nonTextRoles.contains(role) {
            return false
        }
        await Self.waitForModifiersReleased()
        let source = CGEventSource(stateID: .hidSystemState)
        for chunk in Self.chunks(text) {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            else { return false }
            // Empty flags so a modifier pressed meanwhile cannot turn text into shortcuts.
            down.flags = []
            up.flags = []
            let units = Array(chunk.utf16)
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            down.post(tap: .cgSessionEventTap)
            up.post(tap: .cgSessionEventTap)
        }
        return true
    }

    /// Focus on these roles turns letters into commands (type-select, toggles, menus).
    private static let nonTextRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole,
        kAXMenuItemRole, kAXSliderRole, kAXListRole, kAXOutlineRole, kAXTableRole,
    ]

    /// At most 20 UTF-16 units per event, never splitting a character.
    private static func chunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var current = ""
        for character in text {
            if !current.isEmpty, current.utf16.count + character.utf16.count > unitsPerKeystroke {
                chunks.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    static func waitForModifiersReleased() async {
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]
        for _ in 0..<200 {
            if CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Clipboard

    static func toClipboard(_ text: String) -> InsertOutcome {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return .clipboard
    }

    // MARK: - AX reads

    static func focusedElement(timeout: Float = timeout) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID()
        else { return nil }
        let element = unsafeDowncast(ref, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    static func isSecure(_ element: AXUIElement) -> Bool {
        string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
            || string(element, kAXRoleAttribute) == kAXSecureTextFieldSubrole
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    static func selectedRange(_ element: AXUIElement) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(ref, to: AXValue.self), .cfRange, &range) else { return nil }
        return range
    }
}

/// The last dictation delivered in this app session, shared by every dictation's inserter.
final class InsertMemory: Sendable {
    private struct Entry: @unchecked Sendable {
        /// AX elements are immutable handles; this one is only compared, never messaged.
        let element: AXUIElement
        let text: String
        let caret: Int?
    }

    private let last = Mutex<Entry?>(nil)

    func remember(_ element: AXUIElement, text: String, caret: Int?) {
        let entry = Entry(element: element, text: text, caret: caret)
        last.withLock { $0 = entry }
    }

    func forget() { last.withLock { $0 = nil } }

    /// The previous dictation's text if it went into this element and no known caret move says otherwise.
    func text(following element: AXUIElement, caret: Int?) -> String? {
        last.withLock { entry in
            guard let entry, CFEqual(entry.element, element) else { return nil }
            if let before = entry.caret, let caret, before != caret { return nil }
            return entry.text
        }
    }
}
