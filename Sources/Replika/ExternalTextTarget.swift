import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreText
import OSLog

@MainActor
struct ExternalTextTarget {
    let selectedText: String
    let bounds: NSRect?
    private enum Origin {
        case editor(Editor)
        case selection(SelectionSource)

        var pid: pid_t {
            switch self {
            case .editor(let editor): editor.pid
            case .selection(let source): source.pid
            }
        }
    }

    private let origin: Origin
    private var activity: SelectionActivity?
    private var verifiesWithCopy = false
    private nonisolated static let eventMarker: Int64 = 0x5265706c696b61
    private static let logger = Logger(subsystem: "local.replika.message-editor", category: "Selection")

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccess() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    enum ReplacementResult {
        case replaced
        case pasteSent
        case failed
    }

    struct ReviewField: @unchecked Sendable {
        let pid: pid_t
        fileprivate let element: AXUIElement
        let text: String
        let frame: CGRect
        let windowFrame: CGRect?
        private let visible: NSRange?

        struct AnnotationGeometry: Sendable {
            let annotation: EditorAnnotation
            let rectangles: [CGRect]
            let typeface: ReviewVisuals.Typeface?
        }

        enum CorrectionResult: String {
            case applied
            case sourceChanged
            case selectionRejected
            case clipboardUnavailable
            case editRejected
        }

        nonisolated func matches(_ other: ReviewField) -> Bool {
            pid == other.pid && CFEqual(element, other.element)
        }

        nonisolated static func prepareWebAccessibility(pid: pid_t) {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return }
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.07)
            let manual = "AXManualAccessibility"
            guard attribute(application, manual) as? Bool != true else { return }
            _ = AXUIElementSetAttributeValue(application, manual as CFString, kCFBooleanTrue)
        }

        nonisolated static func capture(pid: pid_t) -> ReviewField? {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                  let element = focusedElement(in: pid, timeout: 0.07, allowsCopyOnlyEditor: false),
                  !isSecure(element), !hasMultipleRanges(element),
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
            let windowFrame = window.flatMap { frame(of: $0) }
            let visibleFrame = windowFrame.map { field.intersection($0) } ?? field
            guard !visibleFrame.isNull, !visibleFrame.isEmpty else { return nil }
            let visible = range(from: attribute(element, kAXVisibleCharacterRangeAttribute))
            return ReviewField(pid: pid, element: element, text: text, frame: visibleFrame, windowFrame: windowFrame,
                               visible: visible?.length == 0 ? nil : visible)
        }

        nonisolated func isSameDraft(as other: ReviewField) -> Bool {
            matches(other) && frame == other.frame && windowFrame == other.windowFrame
                && visible == other.visible && text.utf16.elementsEqual(other.text.utf16)
        }

        nonisolated func geometry(for annotations: [EditorAnnotation]) -> [AnnotationGeometry]? {
            let source = text as NSString
            let direct = annotations.map { annotation -> AnnotationGeometry in
                let range = visible.map { NSIntersectionRange(annotation.changedRange, $0) } ?? annotation.changedRange
                let rects = rectangles(for: range, in: element, source: source)
                let font = annotation.spelling == nil || rects.isEmpty ? nil : typeface(for: range, in: element)
                return AnnotationGeometry(annotation: annotation, rectangles: rects, typeface: font)
            }
            guard direct.contains(where: { $0.rectangles.isEmpty }) else { return direct }

            // Rich web editors can expose bounds on their text descendants only.
            let fragments = textFragments()
            let resolved = direct.map { geometry -> AnnotationGeometry in
                let annotation = geometry.annotation
                guard geometry.rectangles.isEmpty else { return geometry }
                let span = visible.map { NSIntersectionRange(annotation.changedRange, $0) } ?? annotation.changedRange
                var rects: [CGRect] = []
                var font: ReviewVisuals.Typeface?
                for (node, text, range) in fragments {
                    let overlap = NSIntersectionRange(span, range)
                    guard overlap.length > 0 else { continue }
                    let local = NSRange(location: overlap.location - range.location, length: overlap.length)
                    let bounds = rectangles(for: local, in: node, source: text as NSString)
                    rects.append(contentsOf: bounds)
                    if annotation.spelling != nil, font == nil, !bounds.isEmpty {
                        font = typeface(for: local, in: node)
                    }
                }
                return AnnotationGeometry(annotation: annotation, rectangles: rects, typeface: font)
            }
            let located: [AnnotationGeometry]
            if resolved.contains(where: { $0.rectangles.isEmpty && $0.annotation.spelling != nil }),
               let field = fieldMarkerRange() {
                let fieldStart = AXTextMarkerRangeCopyStartMarker(field)
                located = resolved.map { result in
                    let annotation = result.annotation
                    guard result.rectangles.isEmpty, annotation.spelling != nil,
                          visible.map({ NSIntersectionRange($0, annotation.changedRange) == annotation.changedRange }) ?? true,
                          let rect = markerBounds(for: annotation.changedRange, fieldStart: fieldStart) else { return result }
                    return AnnotationGeometry(annotation: annotation, rectangles: [rect], typeface: nil)
                }
            } else {
                located = resolved
            }
            return located.contains(where: { !$0.rectangles.isEmpty }) || canLocateText ? located : nil
        }

        private nonisolated func fieldMarkerRange() -> AXTextMarkerRange? {
            guard let value = parameterized(element, "AXTextMarkerRangeForUIElement", element),
                  CFGetTypeID(value) == AXTextMarkerRangeGetTypeID(),
                  let exposed = parameterized(element, "AXStringForTextMarkerRange", value) as? String,
                  exposed.utf16.elementsEqual(text.utf16) else { return nil }
            return (value as! AXTextMarkerRange)
        }

        nonisolated func caretBounds(at offset: Int) -> CGRect? {
            let caret = NSRange(location: offset, length: 0)
            guard valid(caret, in: text) else { return nil }
            if let native = rawTextBounds(in: element, range: caret), let rect = validatedCaret(native) { return rect }
            if let selection = selectedMarkerRange(),
               let rect = markerCaret(AXTextMarkerRangeCopyEndMarker(selection)) { return rect }
            let source = text as NSString
            let fieldStart = fieldMarkerRange().map { AXTextMarkerRangeCopyStartMarker($0) }
            if let fieldStart, let marker = marker(atPrefix: source.substring(to: offset), fieldStart: fieldStart),
               let rect = markerCaret(marker) { return rect }
            guard source.length > 0 else { return nil }
            let character = source.rangeOfComposedCharacterSequence(at: min(offset, source.length - 1))
            let bounds = rectangles(for: character, in: element, source: source).first
                ?? fieldStart.flatMap { markerBounds(for: character, fieldStart: $0) }
            guard let bounds, !bounds.isEmpty else { return nil }
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: source.substring(with: character)))
            let glyphs = CTLineGetGlyphRuns(line) as! [CTRun]
            let rtl = glyphs.first.map { CTRunGetStatus($0).contains(.rightToLeft) } ?? false
            let x = (offset == source.length) == rtl ? bounds.minX : bounds.maxX
            return CGRect(x: x, y: bounds.minY, width: 0, height: bounds.height)
        }

        private nonisolated func validatedCaret(_ rect: CGRect) -> CGRect? {
            guard (5...55).contains(rect.height), rect.width <= 6,
                  frame.insetBy(dx: -2, dy: -2).contains(CGPoint(x: rect.midX, y: rect.midY)) else { return nil }
            return CGRect(x: rect.midX, y: rect.minY, width: 0, height: rect.height)
        }

        private nonisolated func markerCaret(_ marker: AXTextMarker) -> CGRect? {
            let range = AXTextMarkerRangeCreate(kCFAllocatorDefault, marker, marker)
            guard let rect = rect(from: parameterized(element, "AXBoundsForTextMarkerRange", range)) else { return nil }
            return validatedCaret(rect)
        }

        private nonisolated func markerBounds(for range: NSRange, fieldStart: AXTextMarker) -> CGRect? {
            guard range.length > 0, valid(range, in: text) else { return nil }
            let source = text as NSString
            let expected = source.substring(with: range)
            let prefix = source.substring(to: range.location)
            guard let first = marker(atPrefix: prefix, fieldStart: fieldStart),
                  let last = marker(atPrefix: prefix + expected, fieldStart: fieldStart),
                  let markers = markerRange(from: first, to: last, matching: expected) else { return nil }
            if let raw = rect(from: parameterized(element, "AXBoundsForTextMarkerRange", markers)) {
                let clipped = raw.intersection(frame)
                if !clipped.isNull, (5...55).contains(clipped.height), clipped.width >= 1,
                   clipped.width <= clipped.height * CGFloat(expected.count + 1),
                   clipped.width < frame.width - 1 || clipped.height < frame.height - 1 { return clipped }
            }
            guard let before = markerCaret(first), let after = markerCaret(last),
                  abs(before.midY - after.midY) <= 2 else { return nil }
            let width = abs(after.midX - before.midX)
            guard width >= 1, width <= before.height * CGFloat(expected.count + 1) else { return nil }
            let clipped = CGRect(x: min(before.midX, after.midX), y: before.minY, width: width, height: before.height)
                .intersection(frame)
            return clipped.isEmpty ? nil : clipped
        }

        private nonisolated func textMarker(at index: Int, preferLeaf: Bool) -> AXTextMarker? {
            if preferLeaf, index > 0,
               let previous = textMarker(at: index - 1, preferLeaf: false),
               let next = parameterized(element, "AXNextTextMarkerForTextMarker", previous),
               CFGetTypeID(next) == AXTextMarkerGetTypeID(),
               parameterized(element, "AXIndexForTextMarker", next) as? Int == index {
                return (next as! AXTextMarker)
            }
            if preferLeaf, index < Int.max,
               let following = textMarker(at: index + 1, preferLeaf: false),
               let previous = parameterized(element, "AXPreviousTextMarkerForTextMarker", following),
               CFGetTypeID(previous) == AXTextMarkerGetTypeID(),
               parameterized(element, "AXIndexForTextMarker", previous) as? Int == index {
                return (previous as! AXTextMarker)
            }
            guard let value = parameterized(element, "AXTextMarkerForIndex", NSNumber(value: index)),
                  CFGetTypeID(value) == AXTextMarkerGetTypeID() else { return nil }
            return (value as! AXTextMarker)
        }

        private nonisolated func markerRange(from start: AXTextMarker, to end: AXTextMarker,
                                             matching text: String) -> AXTextMarkerRange? {
            let range = AXTextMarkerRangeCreate(kCFAllocatorDefault, start, end)
            if text.isEmpty, CFEqual(start, end) { return range }
            guard let actual = parameterized(element, "AXStringForTextMarkerRange", range) as? String,
                  actual.utf16.elementsEqual(text.utf16) else { return nil }
            return range
        }

        private nonisolated func textFragments() -> [(AXUIElement, String, NSRange)] {
            var nodes: [AXUIElement] = []
            var parts: [String] = []
            var stack = [element]
            var remaining = 32
            while let node = stack.popLast() {
                guard remaining > 0 else { return [] }
                remaining -= 1
                AXUIElementSetMessagingTimeout(node, 0.07)
                if attribute(node, kAXRoleAttribute) as? String == kAXStaticTextRole {
                    if let value = textValue(in: node), !value.isEmpty {
                        nodes.append(node)
                        parts.append(value)
                    }
                    continue
                }
                var children: CFArray?
                if AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, remaining + 1, &children)
                    == .success, let elements = children as? [AXUIElement] {
                    stack.append(contentsOf: elements.reversed())
                }
            }
            guard let ranges = Self.fragmentRanges(parts, in: text) else { return [] }
            return zip(zip(nodes, parts), ranges).map { ($0.0.0, $0.0.1, $0.1) }
        }

        nonisolated static func fragmentRanges(_ parts: [String], in text: String) -> [NSRange]? {
            guard !parts.isEmpty else { return nil }
            let source = text as NSString
            var offset = 0
            var matches: [NSRange] = []
            for part in parts {
                let remainder = NSRange(location: offset, length: source.length - offset)
                let match = source.range(of: part, options: .literal, range: remainder)
                guard match.location != NSNotFound,
                      source.substring(with: NSRange(location: offset, length: match.location - offset))
                        .allSatisfy(\.isWhitespace) else { return nil }
                matches.append(match)
                offset = NSMaxRange(match)
            }
            return source.substring(from: offset).allSatisfy(\.isWhitespace) ? matches : nil
        }

        private nonisolated func rectangles(for span: NSRange, in node: AXUIElement, source: NSString) -> [CGRect] {
            guard span.length > 0, NSMaxRange(span) <= source.length else { return [] }
            var cursor = span.location
            var rects: [CGRect] = []
            let end = NSMaxRange(span)
            while cursor < end, rects.count < 6 {
                let lineIndex = parameterized(node, kAXLineForIndexParameterizedAttribute, NSNumber(value: cursor))
                let lineRange = lineIndex.flatMap { index in
                    Self.range(from: parameterized(node, kAXRangeForLineParameterizedAttribute, index))
                } ?? source.lineRange(for: NSRange(location: cursor, length: 0))
                let next = min(end, NSMaxRange(lineRange))
                guard next > cursor else { break }
                appendBounds(from: cursor, to: next, in: node, source: source, depth: 0, to: &rects)
                cursor = next
            }
            return rects
        }

        private nonisolated func typeface(for range: NSRange, in node: AXUIElement) -> ReviewVisuals.Typeface? {
            var positions = CFRange(location: range.location, length: range.length)
            guard let request = AXValueCreate(.cfRange, &positions),
                  let attributed = parameterized(node, kAXAttributedStringForRangeParameterizedAttribute, request) as? NSAttributedString,
                  attributed.length > 0,
                  let dictionary = attributed.attribute(NSAttributedString.Key("AXFont"), at: 0, effectiveRange: nil) as? [String: Any],
                  let name = dictionary["AXFontName"] as? String,
                  let size = dictionary["AXFontSize"] as? NSNumber,
                  (7...60).contains(size.doubleValue) else { return nil }
            return ReviewVisuals.Typeface(name: name, pointSize: CGFloat(size.doubleValue))
        }

        private nonisolated var canLocateText: Bool {
            let offset = visible?.location ?? 0
            let source = text as NSString
            guard offset < source.length else { return false }
            let end = visible.map { min(source.length, NSMaxRange($0)) } ?? source.length
            let probes = [offset, min(offset + 8, end - 1), end - 1]
            return probes.contains { index in
                index >= offset && !rectangles(for: source.rangeOfComposedCharacterSequence(at: index),
                                               in: element, source: source).isEmpty
            }
        }

        nonisolated private func appendBounds(from start: Int, to end: Int, in node: AXUIElement, source: NSString,
                                             depth: Int, to rects: inout [CGRect]) {
            let range = NSRange(location: start, length: end - start)
            guard rects.count < 6, let bounds = rawTextBounds(in: node, range: range) else { return }
            let first = source.rangeOfComposedCharacterSequence(at: start)
            if range.length > first.length,
               let glyph = rawTextBounds(in: node, range: first),
               bounds.height > glyph.height * 1.55, depth < 7 {
                let middle = source.rangeOfComposedCharacterSequence(at: start + range.length / 2).location
                guard middle > start, middle < end else { return }
                appendBounds(from: start, to: middle, in: node, source: source, depth: depth + 1, to: &rects)
                appendBounds(from: middle, to: end, in: node, source: source, depth: depth + 1, to: &rects)
                return
            }
            let clipped = bounds.intersection(frame)
            if range.length <= first.length, clipped.width > clipped.height * 3 { return }
            if range.length < source.length, clipped.width >= frame.width - 1, clipped.height >= frame.height - 1 { return }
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

        fileprivate nonisolated static func frame(of element: AXUIElement) -> CGRect? {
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
        func apply(_ annotation: EditorAnnotation) async -> CorrectionResult {
            guard !IsSecureEventInputEnabled(), let editor = focusedEditor(allowsCopyOnlyEditor: false), editor.pid == pid,
                  CFEqual(editor.element, element), let original = editor.value, original.utf16.elementsEqual(text.utf16),
                  valid(annotation.range, in: original), let oldRange = editor.range,
                  (original as NSString).substring(with: annotation.range).utf16.elementsEqual(annotation.original.utf16)
            else { return .sourceChanged }
            let expected = (original as NSString).replacingCharacters(in: annotation.range, with: annotation.replacement)
            let target = Editor(pid: pid, element: element, range: annotation.range, value: original,
                                allowsCopyOnlyEditor: false)
            let activity = SelectionActivity()
            var fieldStart: AXTextMarker?
            defer {
                if activity.isUnchanged, oldRange != annotation.range,
                   confirmsSelection(of: annotation, in: target, fieldStart: fieldStart) {
                    _ = Self.select(oldRange, on: element)
                }
                activity.stop()
            }

            var selected = confirmsSelection(of: annotation, in: target)
            if !selected, Self.select(annotation.range, on: element) {
                selected = await waitForSelection(of: annotation, in: target, activity: activity)
            }
            if !selected, activity.isUnchanged, !Task.isCancelled, target.sourceIsCurrent(),
               let markerStart = setMarkerSelection(of: annotation) {
                fieldStart = markerStart
                selected = await waitForSelection(of: annotation, in: target, activity: activity, fieldStart: markerStart)
            }
            guard activity.isUnchanged, !Task.isCancelled, target.sourceIsCurrent() else { return .sourceChanged }
            guard selected else { return .selectionRejected }

            if isSettable(element, kAXSelectedTextAttribute) {
                let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString,
                                                          annotation.replacement as CFString)
                if status == .cannotComplete { return .editRejected }
                if status == .success, await target.valueChanges(to: expected, attempts: 12) {
                    return .applied
                }
            }
            guard activity.isUnchanged, !Task.isCancelled,
                  confirmsSelection(of: annotation, in: target, fieldStart: fieldStart) else { return .sourceChanged }
            let clipboard = NSPasteboard.general
            let before = clipboard.changeCount
            guard let saved = ClipboardSnapshot(clipboard), before == clipboard.changeCount else {
                return .clipboardUnavailable
            }
            let owned = clipboard.clearContents()
            defer { if clipboard.changeCount == owned { saved.restore(to: clipboard) } }
            guard clipboard.setString(annotation.replacement, forType: .string), clipboard.changeCount == owned else {
                return .clipboardUnavailable
            }
            guard activity.isUnchanged, !Task.isCancelled,
                  confirmsSelection(of: annotation, in: target, fieldStart: fieldStart) else { return .sourceChanged }
            guard postCommand(kVK_ANSI_V, to: pid) else { return .editRejected }
            return await target.valueChanges(to: expected, attempts: 20) ? .applied : .editRejected
        }

        @MainActor
        private func confirmsSelection(of annotation: EditorAnnotation, in target: Editor, fieldStart: AXTextMarker? = nil) -> Bool {
            guard !IsSecureEventInputEnabled(), target.sourceIsCurrent() else { return false }
            let reported = attribute(element, kAXSelectedTextAttribute) as? String
            if selectionRange(in: element) == annotation.range,
               reported.map({ $0.isEmpty || $0.utf16.elementsEqual(annotation.original.utf16) }) ?? true { return true }

            guard let fieldStart, let markers = selectedMarkerRange(),
                  let excerpt = parameterized(element, "AXStringForTextMarkerRange", markers) as? String,
                  excerpt.utf16.elementsEqual(annotation.original.utf16) else { return false }
            let prefix = (text as NSString).substring(to: annotation.range.location)
            return markerRange(from: fieldStart, to: AXTextMarkerRangeCopyStartMarker(markers), matching: prefix) != nil
        }

        @MainActor
        private func waitForSelection(of annotation: EditorAnnotation, in target: Editor, activity: SelectionActivity,
                                      fieldStart: AXTextMarker? = nil) async -> Bool {
            // Web views can report the previous selection or a collapsed range while a write is pending.
            for _ in 0..<9 {
                guard !Task.isCancelled, activity.isUnchanged,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
                if confirmsSelection(of: annotation, in: target, fieldStart: fieldStart) { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return false
        }

        private nonisolated func selectedMarkerRange() -> AXTextMarkerRange? {
            guard let value = attribute(element, "AXSelectedTextMarkerRange"),
                  CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { return nil }
            return (value as! AXTextMarkerRange)
        }

        private nonisolated func setMarkerSelection(of annotation: EditorAnnotation) -> AXTextMarker? {
            let attributeName = "AXSelectedTextMarkerRange"
            guard isSettable(element, attributeName), let field = fieldMarkerRange() else { return nil }
            let fieldStart = AXTextMarkerRangeCopyStartMarker(field)
            let prefix = (text as NSString).substring(to: annotation.range.location)
            let following = prefix + annotation.original
            guard let start = marker(atPrefix: prefix, fieldStart: fieldStart),
                  let end = marker(atPrefix: following, fieldStart: fieldStart),
                  let selected = markerRange(from: start, to: end, matching: annotation.original),
                  AXUIElementSetAttributeValue(element, attributeName as CFString, selected) == .success else { return nil }
            return fieldStart
        }

        private nonisolated func marker(atPrefix prefix: String, fieldStart: AXTextMarker) -> AXTextMarker? {
            if prefix.isEmpty { return fieldStart }
            if let base = parameterized(element, "AXIndexForTextMarker", fieldStart) as? Int,
               base >= 0, base <= Int.max - prefix.utf16.count,
               let marker = textMarker(at: base + prefix.utf16.count, preferLeaf: true),
               markerRange(from: fieldStart, to: marker, matching: prefix) != nil {
                return marker
            }

            // Some embedded editors provide marker navigation without document-wide indexes.
            var marker = fieldStart
            var distance = prefix.count
            if let selected = selectedMarkerRange() {
                let caret = AXTextMarkerRangeCopyStartMarker(selected)
                let span = AXTextMarkerRangeCreate(kCFAllocatorDefault, fieldStart, caret)
                if let beforeCaret = parameterized(element, "AXStringForTextMarkerRange", span) as? String,
                   text.utf16.starts(with: beforeCaret.utf16), abs(prefix.count - beforeCaret.count) <= distance {
                    marker = caret
                    distance = prefix.count - beforeCaret.count
                }
            }
            guard abs(distance) <= 24 else { return nil }
            let step = distance < 0 ? "AXPreviousTextMarkerForTextMarker" : "AXNextTextMarkerForTextMarker"
            for _ in 0..<abs(distance) {
                guard let next = parameterized(element, step, marker),
                      CFGetTypeID(next) == AXTextMarkerGetTypeID() else { return nil }
                marker = next as! AXTextMarker
            }
            return markerRange(from: fieldStart, to: marker, matching: prefix) != nil ? marker : nil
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
        guard let source = SelectionSource.capture() else { return nil }
        let editor = focusedEditor()
        var target = editor?.accessibilityTarget
        if target?.selectedText.isEmpty == false {
            target?.activity = SelectionActivity()
            logger.info("Captured selection through Accessibility")
            return target
        }
        // Some editors copy the current line when the selection is collapsed.
        if editor?.range?.length == 0, editor?.value != nil { return target }

        // The explicit shortcut also works in views that only expose a Copy action.
        let activity = SelectionActivity()
        if let copied = await copySelection(from: source.pid, while: {
            source.isCurrent() && editor?.isCurrent() != false
        }), activity.isUnchanged, !copied.isEmpty {
            logger.info("Captured selection through the copy action")
            return ExternalTextTarget(selectedText: copied, bounds: target?.bounds,
                                      origin: editor.map(Origin.editor) ?? .selection(source), activity: activity,
                                      verifiesWithCopy: true)
        }
        activity.stop()
        return source.isCurrent() && editor?.isCurrent() != false ? target : nil
    }

    func popupAnchor() -> NSRect? {
        guard case .editor(let editor) = origin else { return nil }
        if let field = ReviewField.capture(pid: editor.pid), CFEqual(field.element, editor.element),
           let range = editor.range, let caret = field.caretBounds(at: NSMaxRange(range)) {
            return Self.screenBounds(caret)
        }
        if let bounds, editor.range?.length != 0 || bounds.width <= 6 { return bounds }
        return Self.fieldAnchor(for: editor.element)
    }

    static func focusedFieldBounds() -> NSRect? {
        guard let editor = focusedEditor() else { return nil }
        return fieldAnchor(for: editor.element)
    }

    private static func fieldAnchor(for element: AXUIElement) -> NSRect? {
        guard let frame = ReviewField.frame(of: element), let rect = screenBounds(frame) else { return nil }
        let x = rect.minX + min(28, rect.width / 2)
        return CGRect(x: x, y: rect.maxY - min(24, rect.height), width: 0, height: min(24, rect.height))
    }

    func replace(with text: String) async -> ReplacementResult {
        defer { activity?.stop() }
        let editor: Editor
        switch origin {
        case .editor(let target):
            editor = target
        case .selection(let source):
            guard source.isCurrent() else { return .failed }
            guard let target = Self.focusedEditor() else {
                return await pasteIntoSelection(text, source: source)
            }
            editor = target
        }
        guard !Task.isCancelled, !IsSecureEventInputEnabled(), editor.canReplace, editor.isCurrent(),
              activity?.isUnchanged != false else { return .failed }
        if verifiesWithCopy, let activity {
            guard activity.isUnchanged, await Self.copySelection(from: editor.pid, while: editor.isCurrent) == selectedText,
                  activity.isUnchanged else { return .failed }
        } else {
            guard editor.accessibilityTarget?.selectedText.utf16.elementsEqual(selectedText.utf16) == true
            else { return .failed }
        }
        if text.utf16.elementsEqual(selectedText.utf16) { return .replaced }

        let expected = editor.value.flatMap { value in
            editor.range.flatMap { range -> String? in
                let source = value as NSString
                guard Self.valid(range, in: value),
                      source.substring(with: range).utf16.elementsEqual(selectedText.utf16) else { return nil }
                return source.replacingCharacters(in: range, with: text)
            }
        }
        if !verifiesWithCopy, Self.isSettable(editor.element, kAXSelectedTextAttribute) {
            let status = AXUIElementSetAttributeValue(editor.element, kAXSelectedTextAttribute as CFString, text as CFString)
            if status == .success {
                guard let expected else { return .pasteSent }
                if await editor.valueChanges(to: expected, attempts: 12) { return .replaced }
            }
            // A timed-out write may have reached the editor already.
            if status == .cannotComplete { return .failed }
        }

        return await Self.pasteTemporarily(text, to: editor.pid, while: {
            activity?.isUnchanged != false && editor.isCurrent()
        }, confirming: {
            if let expected { return await editor.valueChanges(to: expected, attempts: 20) ? .replaced : .failed }
            try? await Task.sleep(for: .milliseconds(450))
            return .pasteSent
        })
    }

    private func pasteIntoSelection(_ text: String, source: SelectionSource) async -> ReplacementResult {
        guard !Task.isCancelled, let activity, activity.isUnchanged, !source.isReadOnly,
              await Self.copySelection(from: source.pid, while: source.isCurrent) == selectedText,
              activity.isUnchanged, source.isCurrent() else { return .failed }
        if text.utf16.elementsEqual(selectedText.utf16) { return .replaced }
        return await Self.pasteTemporarily(text, to: source.pid, while: {
            activity.isUnchanged && source.isCurrent()
        }, confirming: {
            try? await Task.sleep(for: .milliseconds(450))
            return .pasteSent
        })
    }

    private static func pasteTemporarily(_ text: String, to pid: pid_t, while isCurrent: () -> Bool,
                                         confirming: () async -> ReplacementResult) async -> ReplacementResult {
        guard !Task.isCancelled, !IsSecureEventInputEnabled(), isCurrent() else { return .failed }
        let clipboard = NSPasteboard.general
        let baseline = clipboard.changeCount
        guard let saved = ClipboardSnapshot(clipboard), clipboard.changeCount == baseline else { return .failed }
        let owned = clipboard.clearContents()
        defer { if clipboard.changeCount == owned { saved.restore(to: clipboard) } }
        guard clipboard.setString(text, forType: .string), clipboard.changeCount == owned,
              !Task.isCancelled, !IsSecureEventInputEnabled(), isCurrent(),
              postCommand(kVK_ANSI_V, to: pid) else { return .failed }
        return await confirming()
    }

    func waitForApplicationFocus() async {
        for _ in 0..<8 {
            if Task.isCancelled || NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.pid { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    @MainActor
    private struct Editor {
        let pid: pid_t
        let element: AXUIElement
        let range: NSRange?
        let value: String?
        var allowsCopyOnlyEditor = true

        var canReplace: Bool {
            isSettable(element, kAXSelectedTextAttribute) || isSettable(element, kAXValueAttribute)
                || (range != nil && isSettable(element, kAXSelectedTextRangeAttribute)
                    && (attribute(element, "AXEditable") as? Bool != false))
        }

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
            return ExternalTextTarget(selectedText: text, bounds: bounds, origin: .editor(self))
        }

        func sourceIsCurrent() -> Bool {
            guard isTrusted, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let focused = focusedElement(in: pid, allowsCopyOnlyEditor: allowsCopyOnlyEditor),
                  CFEqual(focused, element),
                  !isSecure(element), !hasMultipleRanges(element) else { return false }
            let actual = textValue(in: element)
            if let actual, let value { return actual.utf16.elementsEqual(value.utf16) }
            return actual == nil && value == nil
        }

        func isCurrent() -> Bool {
            sourceIsCurrent() && selectionRange(in: element) == range
        }

        func valueChanges(to expected: String, attempts: Int = 8) async -> Bool {
            for _ in 0..<attempts {
                guard !Task.isCancelled else { return false }
                if let current = textValue(in: element) {
                    if current.utf16.elementsEqual(expected.utf16) { return true }
                    if value.map({ !current.utf16.elementsEqual($0.utf16) }) ?? true { return false }
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return !Task.isCancelled && textValue(in: element)?.utf16.elementsEqual(expected.utf16) == true
        }

    }

    @MainActor
    private struct SelectionSource {
        let pid: pid_t
        let focus: AXUIElement?
        let window: AXUIElement?

        var isReadOnly: Bool {
            guard let focus else { return false }
            return attribute(focus, "AXEditable") as? Bool == false
                || attribute(focus, kAXEnabledAttribute) as? Bool == false
        }

        static func capture() -> SelectionSource? {
            guard isTrusted, !IsSecureEventInputEnabled(),
                  let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  pid != ProcessInfo.processInfo.processIdentifier else { return nil }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.20)
            let focus = ownedElement(attribute(app, kAXFocusedUIElementAttribute), pid: pid, timeout: 0.20)
                ?? ownedElement(attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute), pid: pid, timeout: 0.20)
            let window = ownedElement(attribute(app, kAXFocusedWindowAttribute), pid: pid, timeout: 0.20)
            if let focus {
                guard !isSecure(focus), attribute(focus, "AXProtectedContent") as? Bool != true,
                      attribute(focus, "AXContainsProtectedContent") as? Bool != true else { return nil }
            }
            return SelectionSource(pid: pid, focus: focus, window: window)
        }

        func isCurrent() -> Bool {
            guard let current = Self.capture(), pid == current.pid else { return false }
            return Self.matches(focus, current.focus) && Self.matches(window, current.window)
        }

        private static func matches(_ lhs: AXUIElement?, _ rhs: AXUIElement?) -> Bool {
            if let lhs, let rhs { return CFEqual(lhs, rhs) }
            return lhs == nil && rhs == nil
        }
    }

    private static func copySelection(from pid: pid_t, while isCurrent: () -> Bool) async -> String? {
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

    private static func focusedEditor(allowsCopyOnlyEditor: Bool = true) -> Editor? {
        guard isTrusted, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier,
              let element = focusedElement(in: pid, allowsCopyOnlyEditor: allowsCopyOnlyEditor),
              !hasMultipleRanges(element) else { return nil }
        return Editor(pid: pid, element: element, range: selectionRange(in: element), value: textValue(in: element),
                      allowsCopyOnlyEditor: allowsCopyOnlyEditor)
    }

    private nonisolated static func focusedElement(in pid: pid_t, timeout: Float = 0.25,
                                                    allowsCopyOnlyEditor: Bool = true) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        let reported = ownedElement(attribute(app, kAXFocusedUIElementAttribute), pid: pid, timeout: timeout)
        if let reported {
            guard !isSecure(reported) else { return nil }
            if isTextEditor(reported, allowsCopyOnlyEditor: allowsCopyOnlyEditor) { return reported }
        }
        let window = ownedElement(attribute(app, kAXFocusedWindowAttribute), pid: pid, timeout: timeout)
        let system = AXUIElementCreateSystemWide()
        let focusAnswers = [attribute(system, kAXFocusedUIElementAttribute),
                            window.flatMap { attribute($0, kAXFocusedUIElementAttribute) },
                            reported.flatMap { attribute($0, kAXFocusedUIElementAttribute) }]
        for answer in focusAnswers {
            guard let focus = ownedElement(answer, pid: pid, timeout: timeout) else { continue }
            guard !isSecure(focus) else { return nil }
            if let editor = textEditorAncestor(of: focus, pid: pid, timeout: timeout,
                                               allowsCopyOnlyEditor: allowsCopyOnlyEditor) {
                return editor
            }
        }
        guard let reported else { return nil }
        if let editor = textEditorAncestor(of: reported, pid: pid, timeout: timeout,
                                           allowsCopyOnlyEditor: allowsCopyOnlyEditor) {
            return editor
        }
        return textEditorAtWebSelection(in: reported, pid: pid, timeout: timeout,
                                        allowsCopyOnlyEditor: allowsCopyOnlyEditor)
    }

    private nonisolated static func ownedElement(_ value: CFTypeRef?, pid: pid_t, timeout: Float) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    private nonisolated static func isTextEditor(_ element: AXUIElement, allowsCopyOnlyEditor: Bool) -> Bool {
        guard !isSecure(element),
              attribute(element, "AXProtectedContent") as? Bool != true,
              attribute(element, "AXContainsProtectedContent") as? Bool != true,
              attribute(element, kAXEnabledAttribute) as? Bool != false,
              attribute(element, "AXEditable") as? Bool != false,
              let role = attribute(element, kAXRoleAttribute) as? String else { return false }
        if role == kAXTextAreaRole || role == kAXTextFieldRole { return true }
        if role == "AXGroup" {
            return attribute(element, "AXEditable") as? Bool == true
                && isSettable(element, kAXSelectedTextRangeAttribute)
        }
        guard allowsCopyOnlyEditor, !["AXApplication", "AXWindow", "AXWebArea", "AXScrollArea"].contains(role) else {
            return false
        }
        return role == kAXComboBoxRole || isSettable(element, kAXSelectedTextAttribute)
            || (isSettable(element, kAXValueAttribute) && textValue(in: element) != nil)
    }

    private nonisolated static func textEditorAncestor(of element: AXUIElement, pid: pid_t, timeout: Float,
                                                       allowsCopyOnlyEditor: Bool) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<12 {
            guard let node = current, !isSecure(node) else { break }
            if isTextEditor(node, allowsCopyOnlyEditor: allowsCopyOnlyEditor) { return node }
            let role = attribute(node, kAXRoleAttribute) as? String
            if role == "AXWebArea" || role == "AXWindow" { break }
            current = ownedElement(attribute(node, kAXParentAttribute), pid: pid, timeout: timeout)
        }
        return nil
    }

    // Chromium can report a web container as the focused object. Use its selection only
    // when both ends resolve to the same field and that field still advertises keyboard focus.
    private nonisolated static func textEditorAtWebSelection(in element: AXUIElement, pid: pid_t, timeout: Float,
                                                             allowsCopyOnlyEditor: Bool) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<12 {
            guard let node = current, let role = attribute(node, kAXRoleAttribute) as? String,
                  ["AXWebArea", "AXGroup", "AXScrollArea"].contains(role) else { break }
            if let selection = attribute(node, "AXSelectedTextMarkerRange"),
               CFGetTypeID(selection) == AXTextMarkerRangeGetTypeID() {
                let range = selection as! AXTextMarkerRange
                let endpoints = [AXTextMarkerRangeCopyStartMarker(range), AXTextMarkerRangeCopyEndMarker(range)]
                let editors = endpoints.compactMap { marker in
                    ownedElement(parameterized(node, "AXUIElementForTextMarker", marker), pid: pid, timeout: timeout)
                        .flatMap { textEditorAncestor(of: $0, pid: pid, timeout: timeout,
                                                      allowsCopyOnlyEditor: allowsCopyOnlyEditor) }
                }
                if editors.count == 2, CFEqual(editors[0], editors[1]),
                   attribute(editors[0], kAXFocusedAttribute) as? Bool == true {
                    return editors[0]
                }
            }
            if role == "AXWebArea" { break }
            current = ownedElement(attribute(node, kAXParentAttribute), pid: pid, timeout: timeout)
        }
        return nil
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
        guard let rect = rawTextBounds(in: element, range: range) else { return nil }
        return screenBounds(rect)
    }

    private static func screenBounds(_ rect: CGRect) -> NSRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        return NSRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    private nonisolated static func rawTextBounds(in element: AXUIElement, range: NSRange) -> CGRect? {
        var characters = CFRange(location: range.location, length: range.length)
        guard let parameter = AXValueCreate(.cfRange, &characters) else { return nil }
        return rect(from: parameterized(element, kAXBoundsForRangeParameterizedAttribute, parameter))
    }

    private nonisolated static func rect(from answer: CFTypeRef?) -> CGRect? {
        guard let value = answer, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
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
