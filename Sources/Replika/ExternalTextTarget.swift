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

    struct ReviewField: @unchecked Sendable {
        let pid: pid_t
        fileprivate let element: AXUIElement
        let text: String
        let frame: CGRect
        private let visible: NSRange?

        nonisolated func matches(_ other: ReviewField) -> Bool {
            pid == other.pid && CFEqual(element, other.element)
        }

        nonisolated static func prepareWebAccessibility(pid: pid_t) {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return }
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.07)
            let manual = "AXManualAccessibility"
            guard attribute(application, manual) as? Bool == false, isSettable(application, manual) else { return }
            _ = AXUIElementSetAttributeValue(application, manual as CFString, kCFBooleanTrue)
        }

        nonisolated static func capture(pid: pid_t) -> ReviewField? {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                  let element = focusedElement(in: pid, timeout: 0.07),
                  !isSecure(element), !hasMultipleRanges(element),
                  attribute(element, "AXProtectedContent") as? Bool != true,
                  attribute(element, "AXContainsProtectedContent") as? Bool != true,
                  attribute(element, kAXEnabledAttribute) as? Bool != false,
                  attribute(element, "AXEditable") as? Bool != false,
                  let role = attribute(element, kAXRoleAttribute) as? String,
                  [kAXTextAreaRole, kAXTextFieldRole].contains(role),
                  attribute(element, kAXSubroleAttribute) as? String != kAXSearchFieldSubrole,
                  let caret = selectionRange(in: element),
                  isSettable(element, kAXSelectedTextRangeAttribute),
                  ((attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue ?? 0) <= LiveReview.maxLength,
                  let text = textValue(in: element), text.utf16.count <= LiveReview.maxLength,
                  valid(caret, in: text), let field = frame(of: element) else { return nil }

            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.07)
            let focusedWindow = attribute(app, kAXFocusedWindowAttribute)
            let window = focusedWindow.flatMap { value in
                CFGetTypeID(value) == AXUIElementGetTypeID() ? (value as! AXUIElement) : nil
            }
            if let window { AXUIElementSetMessagingTimeout(window, 0.07) }
            let visibleFrame = window.flatMap { frame(of: $0) }.map { field.intersection($0) } ?? field
            guard !visibleFrame.isNull, !visibleFrame.isEmpty else { return nil }
            let visible = range(from: attribute(element, kAXVisibleCharacterRangeAttribute))
            return ReviewField(pid: pid, element: element, text: text, frame: visibleFrame,
                               visible: visible?.length == 0 ? nil : visible)
        }

        nonisolated func rectangles(for range: NSRange) -> [CGRect] {
            let span = visible.map { NSIntersectionRange(range, $0) } ?? range
            guard span.length > 0, valid(span, in: text) else { return [] }
            var cursor = span.location
            var rects: [CGRect] = []
            let end = NSMaxRange(span)
            let source = text as NSString
            while cursor < end, rects.count < 6 {
                let lineIndex = parameterized(element, kAXLineForIndexParameterizedAttribute, NSNumber(value: cursor))
                let lineRange = lineIndex.flatMap { index in
                    Self.range(from: parameterized(element, kAXRangeForLineParameterizedAttribute, index))
                } ?? source.lineRange(for: NSRange(location: cursor, length: 0))
                let next = min(end, NSMaxRange(lineRange))
                guard next > cursor else { break }
                appendBounds(from: cursor, to: next, in: source, depth: 0, to: &rects)
                cursor = next
            }
            return rects
        }

        nonisolated func typeface(for range: NSRange) -> ReviewVisuals.Typeface? {
            guard range.length > 0, valid(range, in: text) else { return nil }
            var positions = CFRange(location: range.location, length: range.length)
            guard let request = AXValueCreate(.cfRange, &positions),
                  let attributed = parameterized(element, kAXAttributedStringForRangeParameterizedAttribute, request) as? NSAttributedString,
                  attributed.length > 0,
                  let dictionary = attributed.attribute(NSAttributedString.Key("AXFont"), at: 0, effectiveRange: nil) as? [String: Any],
                  let name = dictionary["AXFontName"] as? String,
                  let size = dictionary["AXFontSize"] as? NSNumber,
                  (7...60).contains(size.doubleValue) else { return nil }
            return ReviewVisuals.Typeface(name: name, pointSize: CGFloat(size.doubleValue))
        }

        nonisolated var canLocateText: Bool {
            let offset = visible?.location ?? 0
            let source = text as NSString
            guard offset < source.length else { return false }
            let end = visible.map { min(source.length, NSMaxRange($0)) } ?? source.length
            let probes = [offset, min(offset + 8, end - 1), end - 1]
            return probes.contains { index in
                index >= offset && !rectangles(for: source.rangeOfComposedCharacterSequence(at: index)).isEmpty
            }
        }

        nonisolated private func appendBounds(from start: Int, to end: Int, in source: NSString,
                                             depth: Int, to rects: inout [CGRect]) {
            let range = NSRange(location: start, length: end - start)
            guard rects.count < 6, let bounds = rawTextBounds(in: element, range: range) else { return }
            if range.length > 1,
               let glyph = rawTextBounds(in: element, range: source.rangeOfComposedCharacterSequence(at: start)),
               bounds.height > glyph.height * 1.55, depth < 7 {
                let middle = source.rangeOfComposedCharacterSequence(at: start + range.length / 2).location
                guard middle > start, middle < end else { return }
                appendBounds(from: start, to: middle, in: source, depth: depth + 1, to: &rects)
                appendBounds(from: middle, to: end, in: source, depth: depth + 1, to: &rects)
                return
            }
            let clipped = bounds.intersection(frame)
            if range.length == 1, clipped.width > clipped.height * 3 { return }
            if !clipped.isNull, clipped.width >= 1, (5...55).contains(clipped.height) {
                if let last = rects.last, abs(last.midY - clipped.midY) <= 2,
                   last.insetBy(dx: -2, dy: 0).intersects(clipped) {
                    rects[rects.count - 1] = last.union(clipped)
                } else {
                    rects.append(clipped)
                }
            }
        }

        private nonisolated static func range(from value: CFTypeRef?) -> NSRange? {
            guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            guard AXValueGetValue(value as! AXValue, .cfRange, &range),
                  range.location >= 0, range.length >= 0, range.location <= Int.max - range.length else { return nil }
            return NSRange(location: range.location, length: range.length)
        }

        private nonisolated static func frame(of element: AXUIElement) -> CGRect? {
            guard let position = attribute(element, kAXPositionAttribute),
                  let size = attribute(element, kAXSizeAttribute),
                  CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var dimensions = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
                  [origin.x, origin.y, dimensions.width, dimensions.height].allSatisfy(\.isFinite),
                  dimensions.width > 0, dimensions.height > 0 else { return nil }
            return CGRect(origin: origin, size: dimensions)
        }

        @MainActor
        func apply(_ annotation: EditorAnnotation) async -> Bool {
            guard !IsSecureEventInputEnabled(), let editor = focusedEditor(), editor.pid == pid,
                  CFEqual(editor.element, element), let original = editor.value, original.utf16.elementsEqual(text.utf16),
                  valid(annotation.range, in: original), let oldRange = editor.range,
                  (original as NSString).substring(with: annotation.range) == annotation.original else { return false }
            let expected = (original as NSString).replacingCharacters(in: annotation.range, with: annotation.replacement)
            guard Self.select(annotation.range, on: element) else { return false }
            let target = Editor(pid: pid, element: element, range: annotation.range, value: original)
            defer {
                if target.isCurrent() { _ = Self.select(oldRange, on: element) }
            }
            if isSettable(element, kAXSelectedTextAttribute) {
                let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString,
                                                          annotation.replacement as CFString)
                if status == .success { return await target.valueChanges(to: expected) }
                if status == .cannotComplete { return false }
            }
            guard target.isCurrent() else { return false }
            let clipboard = NSPasteboard.general
            let before = clipboard.changeCount
            guard let saved = ClipboardSnapshot(clipboard), before == clipboard.changeCount else { return false }
            let owned = clipboard.clearContents()
            defer { if clipboard.changeCount == owned { saved.restore(to: clipboard) } }
            guard clipboard.setString(annotation.replacement, forType: .string), clipboard.changeCount == owned,
                  target.isCurrent(), postCommand(kVK_ANSI_V, to: pid) else { return false }
            return await target.valueChanges(to: expected)
        }

        private nonisolated static func select(_ range: NSRange, on element: AXUIElement) -> Bool {
            var selection = CFRange(location: range.location, length: range.length)
            guard let value = AXValueCreate(.cfRange, &selection) else { return false }
            return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }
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

    func waitForApplicationFocus() async {
        for _ in 0..<8 {
            if Task.isCancelled || NSWorkspace.shared.frontmostApplication?.processIdentifier == editor.pid { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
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

    private nonisolated static func focusedElement(in pid: pid_t, timeout: Float = 0.25) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let result = attribute(app, kAXFocusedUIElementAttribute) ??
                attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute),
              CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let element = result as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    private nonisolated static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private nonisolated static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &result) == .success && result.boolValue
    }

    private nonisolated static func isSecure(_ element: AXUIElement) -> Bool {
        attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }

    private nonisolated static func hasMultipleRanges(_ element: AXUIElement) -> Bool {
        ((attribute(element, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) > 1
    }

    private nonisolated static func selectionRange(in element: AXUIElement) -> NSRange? {
        guard let value = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    private nonisolated static func textValue(in element: AXUIElement) -> String? {
        let value = attribute(element, kAXValueAttribute)
        if let text = value as? String { return text }
        if let text = value as? NSAttributedString { return text.string }
        if (attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == 0 { return "" }
        return nil
    }

    private static func textBounds(in element: AXUIElement, range: NSRange) -> NSRect? {
        guard let primary = NSScreen.screens.first, let rect = rawTextBounds(in: element, range: range) else { return nil }
        return NSRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    private nonisolated static func rawTextBounds(in element: AXUIElement, range: NSRange) -> CGRect? {
        var characters = CFRange(location: range.location, length: range.length)
        guard let parameter = AXValueCreate(.cfRange, &characters) else { return nil }
        guard let value = parameterized(element, kAXBoundsForRangeParameterizedAttribute, parameter),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect),
              [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite), rect.height > 0 else { return nil }
        return rect
    }

    private nonisolated static func parameterized(_ element: AXUIElement, _ attribute: String,
                                                   _ parameter: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(element, attribute as CFString, parameter, &value)
            == .success ? value : nil
    }

    private nonisolated static func valid(_ range: NSRange, in text: String) -> Bool {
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
