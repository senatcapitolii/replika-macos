import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog

@MainActor
struct ExternalTextTarget {
    let selectedText: String
    let bounds: NSRect?
    private let editor: Editor
    private var activity: SelectionActivity?
    private nonisolated static let eventMarker: Int64 = 0x5265706c696b61
    private static let logger = Logger(subsystem: "local.replika.message-editor", category: "Selection")

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccess() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func capture() -> ExternalTextTarget? {
        focusedEditor()?.accessibilityTarget
    }

    static func captureForShortcut() async -> ExternalTextTarget? {
        guard let editor = focusedEditor() else {
            logger.info("No accessible editor is focused")
            return nil
        }
        let target = editor.accessibilityTarget
        if let target, !target.selectedText.isEmpty {
            logger.info("Captured selection through Accessibility")
            return target
        }
        if editor.value == "" { return target }

        // Some editors expose focus but implement text selection only through their copy action.
        let activity = SelectionActivity()
        if let copied = await editor.copySelection(), activity.isUnchanged, !copied.isEmpty {
            logger.info("Captured selection through the editor copy action")
            return ExternalTextTarget(selectedText: copied, bounds: target?.bounds, editor: editor, activity: activity)
        }
        activity.stop()
        return editor.isCurrent() ? target : nil
    }

    func replace(with text: String) async -> Bool {
        defer { activity?.stop() }
        guard !Task.isCancelled, editor.isCurrent() else { return false }
        if let activity {
            guard activity.isUnchanged, await editor.copySelection() == selectedText, activity.isUnchanged else { return false }
        } else {
            guard editor.accessibilityTarget?.selectedText == selectedText else { return false }
        }
        if text == selectedText { return true }

        let expected = editor.value.flatMap { value in
            editor.range.flatMap { range in
                Self.valid(range, in: value) ? (value as NSString).replacingCharacters(in: range, with: text) : nil
            }
        }
        if activity == nil, Self.isSettable(editor.element, kAXSelectedTextAttribute) {
            let status = AXUIElementSetAttributeValue(editor.element, kAXSelectedTextAttribute as CFString, text as CFString)
            if status == .success {
                guard let expected else { return true }
                return await editor.valueChanges(to: expected)
            }
            // A timed-out write may have reached the editor already.
            if status == .cannotComplete { return false }
        }

        guard !Task.isCancelled, activity?.isUnchanged != false, editor.isCurrent(),
              NSPasteboard.general.string(forType: .string) == text,
              Self.postCommand(kVK_ANSI_V, to: editor.pid) else { return false }
        if let expected, activity == nil { return await editor.valueChanges(to: expected) }
        return true
    }

    @MainActor
    private struct Editor {
        let pid: pid_t
        let element: AXUIElement
        let range: NSRange?
        let value: String?

        var accessibilityTarget: ExternalTextTarget? {
            let exposed = attribute(element, kAXSelectedTextAttribute) as? String
            let text: String
            if let exposed, !exposed.isEmpty {
                text = exposed
            } else if let range, let value, valid(range, in: value) {
                text = (value as NSString).substring(with: range)
            } else {
                return nil
            }
            let bounds = range.flatMap { textBounds(in: element, range: $0) }
            return ExternalTextTarget(selectedText: text, bounds: bounds, editor: self)
        }

        func isCurrent() -> Bool {
            guard isTrusted, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let focused = focusedElement(in: pid), CFEqual(focused, element),
                  !isSecure(element), !hasMultipleRanges(element), selectionRange(in: element) == range else { return false }
            return textValue(in: element) == value
        }

        func valueChanges(to expected: String) async -> Bool {
            let current = textValue(in: element)
            if current == expected { return true }
            if current != value { return false }
            try? await Task.sleep(for: .milliseconds(160))
            return !Task.isCancelled && textValue(in: element) == expected
        }

        func copySelection() async -> String? {
            let clipboard = NSPasteboard.general
            let baseline = clipboard.changeCount
            guard isCurrent(), let saved = ClipboardSnapshot(clipboard), clipboard.changeCount == baseline,
                  postCommand(kVK_ANSI_C, to: pid) else { return nil }
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(20))
                let current = clipboard.changeCount
                if current == baseline {
                    if Task.isCancelled { return nil }
                    continue
                }
                // Leave a newer clipboard owner alone if another copy overtook this request.
                guard current == baseline + 1 else { return nil }
                let copied = clipboard.string(forType: .string)
                guard clipboard.changeCount == current else { return nil }
                saved.restore(to: clipboard)
                return !Task.isCancelled && isCurrent() ? copied : nil
            }
            return nil
        }
    }

    private struct ClipboardSnapshot {
        let items: [NSPasteboardItem]

        init?(_ clipboard: NSPasteboard) {
            var copies: [NSPasteboardItem] = []
            for item in clipboard.pasteboardItems ?? [] {
                let copy = NSPasteboardItem()
                for type in item.types {
                    guard let data = item.data(forType: type), copy.setData(data, forType: type) else { return nil }
                }
                copies.append(copy)
            }
            items = copies
        }

        func restore(to clipboard: NSPasteboard) {
            clipboard.clearContents()
            if !items.isEmpty { clipboard.writeObjects(items) }
        }
    }

    // Monitor state is used on the main actor. The native handle is released with its owner.
    private final class SelectionActivity: @unchecked Sendable {
        private var monitor: Any?
        @MainActor private(set) var isUnchanged = true

        @MainActor
        init() {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != eventMarker else { return }
                DispatchQueue.main.async { self?.isUnchanged = false }
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        @MainActor
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    private static func focusedEditor() -> Editor? {
        guard isTrusted, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier,
              let element = focusedElement(in: pid), !isSecure(element), !hasMultipleRanges(element),
              attribute(element, kAXEnabledAttribute) as? Bool != false else { return nil }
        let role = attribute(element, kAXRoleAttribute) as? String
        let textRoles = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole]
        guard role.map(textRoles.contains) == true ||
                isSettable(element, kAXSelectedTextAttribute) || isSettable(element, kAXValueAttribute) else { return nil }
        return Editor(pid: pid, element: element, range: selectionRange(in: element), value: textValue(in: element))
    }

    private static func focusedElement(in pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let result = attribute(app, kAXFocusedUIElementAttribute) ??
                attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute),
              CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let element = result as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &result) == .success && result.boolValue
    }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }

    private static func hasMultipleRanges(_ element: AXUIElement) -> Bool {
        ((attribute(element, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) > 1
    }

    private static func selectionRange(in element: AXUIElement) -> NSRange? {
        guard let value = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    private static func textValue(in element: AXUIElement) -> String? {
        let value = attribute(element, kAXValueAttribute)
        if let text = value as? String { return text }
        if let text = value as? NSAttributedString { return text.string }
        if (attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == 0 { return "" }
        return nil
    }

    private static func textBounds(in element: AXUIElement, range: NSRange) -> NSRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        var characters = CFRange(location: range.location, length: range.length)
        guard let parameter = AXValueCreate(.cfRange, &characters) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &value
        ) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isNull, rect.height > 0 else { return nil }
        return NSRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func valid(_ range: NSRange, in text: String) -> Bool {
        let length = text.utf16.count
        return range.location <= length && range.length <= length - range.location
    }

    private static func postCommand(_ key: Int, to pid: pid_t) -> Bool {
        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: eventMarker)
            event.postToPid(pid)
        }
        return true
    }
}
