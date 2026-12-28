import AppKit
import ApplicationServices
import Carbon.HIToolbox

@MainActor
struct ExternalTextTarget {
    let selectedText: String
    let bounds: NSRect?
    private let element: AXUIElement
    private let pid: pid_t
    private let range: NSRange
    private let originalValue: String?

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccess() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func capture() -> ExternalTextTarget? {
        guard isTrusted, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier,
              let element = focusedElement(in: pid),
              attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              isSettable(element, kAXSelectedTextAttribute) || isSettable(element, kAXValueAttribute),
              let range = selectionRange(in: element) else { return nil }

        let value = textValue(in: element)
        let selectedText: String
        if range.length == 0 {
            // The range alone cannot distinguish an unchanged caret from a newly edited field.
            guard value != nil else { return nil }
            selectedText = ""
        } else if let text = attribute(element, kAXSelectedTextAttribute) as? String, !text.isEmpty {
            selectedText = text
        } else if let value, let text = substring(value, at: range) {
            selectedText = text
        } else {
            return nil
        }

        return ExternalTextTarget(
            selectedText: selectedText, bounds: textBounds(in: element, range: range),
            element: element, pid: pid, range: range, originalValue: value
        )
    }

    func isCurrent() -> Bool {
        guard Self.isTrusted, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focused = Self.focusedElement(in: pid), CFEqual(focused, element),
              Self.attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              Self.selectionRange(in: element) == range else { return false }
        let value = Self.textValue(in: element)
        guard value == originalValue else { return false }
        if range.length == 0 { return value != nil }
        let exposedSelection = Self.attribute(element, kAXSelectedTextAttribute) as? String
        let current = exposedSelection.flatMap { $0.isEmpty ? nil : $0 } ?? value.flatMap { Self.substring($0, at: range) }
        return current == selectedText
    }

    func replace(with text: String) async -> Bool {
        guard isCurrent() else { return false }
        if text == selectedText { return true }

        let expected = originalValue.flatMap { Self.replacing($0, at: range, with: text) }
        if Self.isSettable(element, kAXSelectedTextAttribute) {
            let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            if status == .success {
                guard let expected else { return true }
                return await valueChanges(to: expected)
            }
            // A timed-out write may have reached the editor already.
            if status == .cannotComplete { return false }
        }

        guard isCurrent(), NSPasteboard.general.string(forType: .string) == text,
              CGPreflightPostEventAccess(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        if let expected { return await valueChanges(to: expected) }
        return true
    }

    private func valueChanges(to expected: String) async -> Bool {
        let current = Self.textValue(in: element)
        if current == expected { return true }
        if current != originalValue { return false }
        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled else { return false }
        return Self.textValue(in: element) == expected
    }

    private static func focusedElement(in pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let result = attribute(app, kAXFocusedUIElementAttribute),
              CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let element = result as! AXUIElement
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

    private static func selectionRange(in element: AXUIElement) -> NSRange? {
        if let ranges = attribute(element, kAXSelectedTextRangesAttribute) as? [Any], ranges.count > 1 {
            return nil
        }
        guard let value = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    private static func textValue(in element: AXUIElement) -> String? {
        if let value = attribute(element, kAXValueAttribute) as? String { return value }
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

    private static func substring(_ text: String, at range: NSRange) -> String? {
        let value = text as NSString
        guard range.location <= value.length, range.length <= value.length - range.location else { return nil }
        return value.substring(with: range)
    }

    private static func replacing(_ text: String, at range: NSRange, with replacement: String) -> String? {
        let value = text as NSString
        guard range.location <= value.length, range.length <= value.length - range.location else { return nil }
        return value.replacingCharacters(in: range, with: replacement)
    }
}
