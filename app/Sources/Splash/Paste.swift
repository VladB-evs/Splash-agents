import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Puts text into the text field that has the keyboard, in any app.
@MainActor
enum Paste {
    static var allowed: Bool { AXIsProcessTrusted() }

    /// Shows the system's question where Splash lacks the Accessibility permission.
    static func askForAccess() {
        // The value of kAXTrustedCheckOptionPrompt, a global that Swift 6 refuses.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// The list of System Settings where the user allows it: the system's question shows only once.
    static func openSettings() {
        askForAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Asks an Electron app or a browser to report its fields, which it does not do unasked.
    static func wake() {
        guard allowed, let front = NSWorkspace.shared.frontmostApplication, front != .current else { return }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = focused()
    }

    /// A text field that took a paste.
    struct Field {
        fileprivate let element: AXUIElement
        /// What it held just after.
        let text: String

        /// What it holds now; nil once it is gone.
        @MainActor var now: String? { Paste.value(element) }
    }

    /// Pastes `text`; why it may not be in a field, or nil where it is. `landed` gets the field once it holds the text.
    static func insert(_ text: String, sent: () -> Void, landed: (Field) -> Void) async throws -> String? {
        // Splash's own fields need no permission.
        if NSWorkspace.shared.frontmostApplication == .current {
            guard let field = NSApp.keyWindow?.firstResponder as? NSTextView, field.isEditable else {
                return "No text field was selected."
            }
            field.insertText(text, replacementRange: field.selectedRange())
            sent()
            return nil
        }
        guard allowed else { return "Splash needs the Accessibility permission to paste." }
        var element = focused()
        // A browser that reports its page alone has not said where the keyboard is.
        if let found = element, role(found) == "AXWebArea" { element = nil }
        if let element, !editable(element) { return "No text field was selected." }
        let before = element.flatMap(value)

        let board = NSPasteboard.general
        let kept = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        board.clearContents()
        board.setString(text, forType: .string)
        // Clipboard managers skip what is marked so.
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let count = board.changeCount
        pressPaste()
        sent()
        // Enter may empty the field soon after, so it is read at once and again.
        var changed = false
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(50))
            guard !changed, let element, let now = value(element), now != before else { continue }
            changed = true
            landed(Field(element: element, text: now))
        }
        // What was copied before comes back, unless something else was copied meanwhile.
        if board.changeCount == count {
            board.clearContents()
            board.writeObjects(kept.map { types in
                let item = NSPasteboardItem()
                for (type, data) in types { item.setData(data, forType: type) }
                return item
            })
        }

        guard let element else { return "Splash could not see a text field. Check that the text arrived." }
        if !changed, let before, value(element) == before { return "The text field did not change." }
        return nil
    }

    private static func pressPaste() {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }

    private static func focused() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var found: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &found) == .success,
              let found, CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }

    private static func value(_ element: AXUIElement) -> String? {
        var found: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &found) == .success else { return nil }
        return found as? String
    }

    private static func role(_ element: AXUIElement) -> String {
        var found: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &found)
        return found as? String ?? ""
    }

    private static func editable(_ element: AXUIElement) -> Bool {
        if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role(element)) { return true }
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
        return settable.boolValue
    }
}
