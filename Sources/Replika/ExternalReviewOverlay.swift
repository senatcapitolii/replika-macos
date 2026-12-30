import AppKit

@MainActor
final class ExternalReviewOverlay {
    struct SpellingWord: Equatable {
        let text: NSAttributedString
        let frame: CGRect
        let leadingClip: CGFloat
        let hint: CGRect
    }

    struct Mark: Equatable {
        let annotation: EditorAnnotation
        let bounds: CGRect
        var caption: String? = nil
        var spellingWord: SpellingWord? = nil
        var showsLetterHint = true
        var typeface: ReviewVisuals.Typeface? = nil
        var viewport: CGRect? = nil
    }

    private final class MarkView: NSView {
        private let mark: Mark
        private let ink: NSRect
        private let letterHint: NSRect?
        private let action: () -> Void
        private let onHover: (Bool) -> Void
        private var tracking: NSTrackingArea?
        private var hovered = false

        init(mark: Mark, ink: NSRect, letterHint: NSRect?, action: @escaping () -> Void, onHover: @escaping (Bool) -> Void) {
            self.mark = mark
            self.ink = ink
            self.letterHint = letterHint
            self.action = action
            self.onHover = onHover
            super.init(frame: .zero)
            setAccessibilityRole(.button)
            setAccessibilityLabel(mark.annotation.replacement)
        }

        required init?(coder: NSCoder) { nil }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            if mark.annotation.spelling != nil, letterHint != nil {
                addCursorRect(bounds, cursor: .pointingHand)
            }
        }

        override func updateTrackingAreas() {
            if let tracking { removeTrackingArea(tracking) }
            super.updateTrackingAreas()
            guard mark.annotation.spelling == nil else { return }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) {
            hovered = true
            onHover(true)
            needsDisplay = true
        }

        override func mouseExited(with event: NSEvent) {
            hovered = false
            onHover(false)
            needsDisplay = true
        }

        override func mouseDown(with event: NSEvent) {
            if mark.annotation.spelling != nil { action() }
        }

        override func mouseUp(with event: NSEvent) {
            guard mark.annotation.spelling == nil,
                  bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            if mark.annotation.applies(onClickCount: event.clickCount) {
                action()
            } else {
                onHover(true)
            }
        }

        override func accessibilityPerformPress() -> Bool {
            action()
            return true
        }

        override func draw(_ dirtyRect: NSRect) {
            if let caption = mark.caption {
                NSColor.controlBackgroundColor.withAlphaComponent(0.97).setFill()
                NSBezierPath(roundedRect: ink, xRadius: 4, yRadius: 4).fill()
                drawCaption(caption)
            } else if let spelling = mark.annotation.spelling {
                if let word = mark.spellingWord {
                    NSColor.controlBackgroundColor.withAlphaComponent(0.97).setFill()
                    NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
                    word.text.draw(at: NSPoint(x: ink.minX + 3 - word.leadingClip, y: ink.minY + 1))
                }
                if let letterHint {
                    if mark.spellingWord == nil {
                        NSColor.controlBackgroundColor.withAlphaComponent(0.18).setFill()
                        NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
                        NSColor.controlBackgroundColor.withAlphaComponent(0.95).setFill()
                        NSBezierPath(roundedRect: letterHint, xRadius: 2, yRadius: 2).fill()
                    }
                    ReviewVisuals.glyph(String(spelling.preview.prefix(12)),
                                        center: NSPoint(x: letterHint.midX, y: letterHint.midY),
                                        font: Self.hintFont, color: .systemGreen)
                } else if ink.width >= 1, !spelling.removed.isEmpty {
                    let font = mark.typeface?.font ?? NSFont.systemFont(ofSize: max(8, min(28, ink.height * 0.72)))
                    ReviewVisuals.glyph(spelling.removed, center: NSPoint(x: ink.midX, y: ink.midY),
                                        font: font, color: .systemRed)
                }
            }
            if mark.annotation.spelling == nil {
                let baseline = mark.caption == nil ? ink.minY - 1 : ink.minY + 3
                let inset: CGFloat = mark.caption == nil ? 0 : 6
                ReviewVisuals.wave(from: ink.minX + inset, to: ink.maxX - inset, y: baseline, active: hovered)
            }
        }

        static var hintFont: NSFont { .systemFont(ofSize: 9, weight: .semibold) }

        private func drawCaption(_ caption: String) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let title = NSAttributedString(string: caption, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
            ])
            title.draw(in: NSRect(x: ink.minX + 7, y: ink.midY - 6, width: ink.width - 14, height: 14))
        }
    }

    private var display: [ReviewFloatingPanel] = []
    private var marks: [Mark] = []
    private var hovered: Mark?
    private let preview = ReviewHoverPreview()
    private var badgeMonitor: Any?
    private var pressedBadge: (mark: Mark, point: CGPoint)?

    func anchoredMarks(spelling: [EditorAnnotation], suggestions: [EditorAnnotation], near editor: CGRect) -> [Mark] {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(editor) }) else { return [] }
        let visible = screen.visibleFrame.intersection(editor)
        guard !visible.isNull, visible.height >= 34, visible.width >= 45 else { return [] }
        let surface = visible.insetBy(dx: 6, dy: 3)
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let height: CGFloat = 28
        let available = min(surface.width, 480)
        let left = surface.maxX - available
        let y = surface.minY
        let candidates = spelling.prefix(1) + suggestions.prefix(1) + spelling.dropFirst().prefix(2) + suggestions.dropFirst().prefix(1)
        let selected = candidates.prefix(max(1, min(4, Int((available + 5) / 72))))
        let maximumWidth = (available - CGFloat(max(0, selected.count - 1)) * 5) / CGFloat(max(1, selected.count))
        var x = left
        return selected.compactMap { annotation in
            if annotation.spelling != nil {
                let limit = CGRect(x: x, y: y, width: min(166, maximumWidth), height: height)
                guard let mark = spellingMark(annotation, in: limit, font: font),
                      let word = mark.spellingWord else { return nil }
                x = max(word.frame.maxX, word.hint.maxX) + 5
                return mark
            }
            let source = annotation.original.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let caption = String(source.prefix(24)) + (source.count > 24 ? "…" : "")
            guard !caption.isEmpty else { return nil }
            let measured = ceil((caption as NSString).size(withAttributes: [.font: font]).width) + 15
            let width = min(max(measured, 35), min(166, maximumWidth))
            guard x + width <= left + available else { return nil }
            defer { x += width + 5 }
            return Mark(annotation: annotation, bounds: CGRect(x: x, y: y, width: width, height: 23), caption: caption)
        }
    }

    private func spellingMark(_ annotation: EditorAnnotation, in limit: CGRect, font: NSFont) -> Mark? {
        guard let edit = annotation.spelling else { return nil }
        let original = annotation.original as NSString
        let changed = NSRange(location: edit.offset, length: edit.removed.utf16.count)
        guard original.length > 0, NSMaxRange(changed) <= original.length else { return nil }
        let text = NSMutableAttributedString(string: annotation.original, attributes: [
            .font: font, .foregroundColor: NSColor.labelColor
        ])
        if changed.length > 0 {
            text.addAttribute(.foregroundColor, value: NSColor.systemRed, range: changed)
        }
        let size = text.size()
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let line = NSTextContainer(size: NSSize(width: ceil(size.width) + 2, height: ceil(size.height) + 2))
        line.lineFragmentPadding = 0
        layout.addTextContainer(line)
        storage.addLayoutManager(layout)
        let anchor = changed.length > 0 ? changed : original.rangeOfComposedCharacterSequence(at: min(edit.offset, original.length - 1))
        let ink = withExtendedLifetime(storage) {
            let glyphs = layout.glyphRange(forCharacterRange: anchor, actualCharacterRange: nil)
            return layout.boundingRect(forGlyphRange: glyphs, in: line)
        }
        let width = min(max(26, ceil(size.width) + 6), limit.width)
        let clipped = width - 6
        let offset = min(max(0, ink.midX - clipped / 2), max(0, size.width - clipped))
        let frame = CGRect(x: limit.minX, y: limit.minY, width: width, height: ceil(size.height) + 2)
        let bounds = CGRect(x: frame.minX + 3 + max(0, ink.minX - offset), y: frame.minY + 1,
                            width: min(ink.width, clipped), height: ceil(size.height))
        let hint = previewBounds(edit.preview, over: bounds, within: limit)
        let word = SpellingWord(text: text, frame: frame, leadingClip: offset, hint: hint)
        return Mark(annotation: annotation, bounds: bounds, spellingWord: word,
                    typeface: ReviewVisuals.Typeface(name: font.fontName, pointSize: font.pointSize))
    }

    func show(_ newMarks: [Mark], select: @escaping (Mark) -> Void) {
        guard marks != newMarks else { return }
        clear()
        marks = newMarks
        for mark in marks {
            if mark.caption == nil, let label = mark.annotation.spellingPreview {
                if let word = mark.spellingWord {
                    place(mark, frame: word.frame.union(word.hint), hint: word.hint, interactive: true, select: select)
                } else {
                    if mark.annotation.spelling?.removed.isEmpty == false {
                        place(mark, frame: mark.bounds, hint: nil, interactive: false, select: select)
                    }
                    if mark.showsLetterHint {
                        let hint = previewBounds(label, over: mark.bounds, within: mark.viewport)
                        let surface = NSScreen.screens.first { $0.frame.intersects(hint) }?.visibleFrame
                        var hit = hint.insetBy(dx: -5, dy: 0)
                        hit.size.height += 4
                        if let viewport = mark.viewport { hit = hit.intersection(viewport) }
                        place(mark, frame: surface.map { hit.intersection($0) } ?? hit, hint: hint,
                              interactive: true, select: select)
                    }
                }
            } else if mark.caption == nil {
                let touch = CGRect(x: mark.bounds.minX - 3, y: mark.bounds.minY - 5, width: mark.bounds.width + 6, height: 13)
                place(mark, frame: touch, hint: nil, interactive: true, select: select)
            } else {
                place(mark, frame: mark.bounds, hint: nil, interactive: true, select: select)
            }
        }
        if marks.contains(where: { $0.spellingWord != nil }) {
            badgeMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                let point = NSEvent.mouseLocation
                let isDown = event.type == .leftMouseDown
                DispatchQueue.main.async {
                    self?.handleBadgePress(at: point, isDown: isDown, select: select)
                }
            }
        }
    }

    func clear() {
        if let badgeMonitor { NSEvent.removeMonitor(badgeMonitor) }
        badgeMonitor = nil
        pressedBadge = nil
        hovered = nil
        preview.hide()
        display.forEach { $0.orderOut(nil) }
        display = []
        marks = []
    }

    private func handleBadgePress(at point: CGPoint, isDown: Bool, select: (Mark) -> Void) {
        let mark = marks.first { candidate in
            candidate.spellingWord.map { $0.frame.union($0.hint).contains(point) } ?? false
        }
        if isDown {
            pressedBadge = mark.map { ($0, point) }
        } else {
            let pressed = pressedBadge
            pressedBadge = nil
            guard let mark, let pressed, pressed.mark == mark,
                  abs(point.x - pressed.point.x) <= 4, abs(point.y - pressed.point.y) <= 4 else { return }
            select(mark)
        }
    }

    private func place(_ mark: Mark, frame: CGRect, hint: CGRect?, interactive: Bool, select: @escaping (Mark) -> Void) {
        let ink = (mark.spellingWord?.frame ?? mark.bounds).offsetBy(dx: -frame.minX, dy: -frame.minY)
        let localHint = hint?.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let panel = ReviewFloatingPanel(frame: frame, interactive: interactive)
        let view = MarkView(mark: mark, ink: ink, letterHint: localHint, action: { select(mark) }) { [weak self] inside in
            self?.hover(mark, inside: inside)
        }
        if !interactive { view.setAccessibilityElement(false) }
        panel.contentView = view
        display.append(panel)
        panel.orderFrontRegardless()
    }

    private func hover(_ mark: Mark, inside: Bool) {
        guard mark.annotation.spelling == nil else { return }
        if inside {
            hovered = mark
            preview.update(mark.annotation, at: NSEvent.mouseLocation)
        } else if hovered == mark {
            hovered = nil
            preview.hide()
        }
    }

    private func previewBounds(_ label: String, over rect: CGRect, within limit: CGRect? = nil) -> CGRect {
        let size = (String(label.prefix(12)) as NSString).size(withAttributes: [.font: MarkView.hintFont])
        let idealWidth = max(8, ceil(size.width) + 6)
        let limits = limit ?? NSScreen.screens.first { $0.frame.intersects(rect) }?.visibleFrame ?? rect.insetBy(dx: -idealWidth, dy: -10)
        let width = min(idealWidth, limits.width)
        let height = min(ceil(size.height), limits.height)
        return CGRect(x: min(max(limits.minX, rect.midX - width / 2), limits.maxX - width),
                      y: min(max(limits.minY, rect.maxY - 1), limits.maxY - height),
                      width: width, height: height)
    }
}
