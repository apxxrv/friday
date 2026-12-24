import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FridayCore

/// Double-tap Fn: the selected text in the focused field, sent to the cleanup model and replaced
/// by its fixed version. The field is only written while it still holds the same selection.
enum SelectionFix {
    struct Selection: @unchecked Sendable {
        /// AX elements are immutable handles, safe to message from any thread.
        let element: AXUIElement
        let text: String
        /// Read through a text-marker range: the field's reported selection range is wrong, so an
        /// Accessibility write would land somewhere else.
        let markerOnly: Bool
    }

    /// Nil without Accessibility, in a password field, or with nothing selected.
    static func read() -> Selection? {
        guard AXIsProcessTrusted(), let element = AccessibilityInserter.focusedElement(),
              !AccessibilityInserter.isSecure(element),
              let (text, markerOnly) = selectedText(element),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return Selection(element: element, text: text, markerOnly: markerOnly)
    }

    /// Chromium browsers leave `AXSelectedText` empty in web text boxes and report the selection
    /// only as a text-marker range.
    private static func selectedText(_ element: AXUIElement) -> (String, markerOnly: Bool)? {
        if let text = AccessibilityInserter.string(element, kAXSelectedTextAttribute), !text.isEmpty { return (text, false) }
        var marker: CFTypeRef?
        var text: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &marker) == .success,
              let marker,
              AXUIElementCopyParameterizedAttributeValue(
                  element, "AXStringForTextMarkerRange" as CFString, marker, &text) == .success
        else { return nil }
        return (text as? String).map { ($0, true) }
    }

    /// Replaces the selection when it is unchanged: an Accessibility write, or else a paste over the
    /// still-selected text. Anything in doubt leaves the fix on the clipboard, never written over something else.
    static func replace(_ selection: Selection, with fixed: String) async -> InsertOutcome {
        let text = keepingEdges(of: selection.text, around: fixed)
        guard text != selection.text else { return .inserted }
        guard let focused = AccessibilityInserter.focusedElement(), CFEqual(focused, selection.element),
              selectedText(selection.element)?.0 == selection.text
        else { return AccessibilityInserter.toClipboard(text) }
        if !selection.markerOnly, case .landed = AccessibilityInserter.writeSelectedText(text, into: selection.element) {
            return .inserted
        }
        return await paste(text, into: selection.element)
    }

    /// ⌘V over the selection, then the user's clipboard comes back. If the field can be read and the
    /// fix is not in it, the fix stays on the clipboard instead.
    private static func paste(_ text: String, into element: AXUIElement) async -> InsertOutcome {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return AccessibilityInserter.toClipboard(text) }
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        _ = AccessibilityInserter.toClipboard(text)
        await AccessibilityInserter.waitForModifiersReleased()
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return .clipboard }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        var landed: Bool?
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(100))
            guard let value = AccessibilityInserter.string(element, kAXValueAttribute) else { continue }
            landed = squeezed(value).contains(squeezed(text))
            if landed == true { break }
        }
        if landed == false { return .clipboard }
        // The app reads the pasteboard when it handles ⌘V; restoring sooner could paste the old contents.
        try? await Task.sleep(for: .milliseconds(300))
        pasteboard.clearContents()
        pasteboard.writeObjects(saved.map { pairs in
            let item = NSPasteboardItem()
            for (type, data) in pairs { item.setData(data, forType: type) }
            return item
        })
        return .inserted
    }

    /// Web editors rewrite spaces and line breaks, so the check ignores whitespace.
    private static func squeezed(_ s: String) -> String { s.filter { !$0.isWhitespace } }

    /// The model trims its answer; a selection that began or ended with a space or newline keeps it.
    private static func keepingEdges(of original: String, around fixed: String) -> String {
        let leading = original.prefix { $0.isWhitespace }
        let trailing = String(original.reversed().prefix { $0.isWhitespace }.reversed())
        return leading + fixed + trailing
    }
}
