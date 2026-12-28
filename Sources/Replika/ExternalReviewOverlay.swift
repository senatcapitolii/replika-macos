import AppKit

@MainActor
final class ExternalReviewOverlay {
    struct Mark: Equatable {
        let annotation: EditorAnnotation
        let bounds: CGRect
        var caption: String? = nil
        var showsLetterHint = true
        var typeface: ReviewVisuals.Typeface? = nil

        @MainActor
        var animationBounds: CGRect {
            guard let caption, let spelling = annotation.spelling, let arrow = caption.range(of: " → ") else {
                return bounds
            }
            let original = String(caption[..<arrow.lowerBound]) as NSString
            let font = NSFont.systemFont(ofSize: 11, weight: .medium)
            let prefix = original.substring(to: min(spelling.offset, original.length)) as NSString
            let offset = prefix.size(withAttributes: [.font: font]).width
            let x = min(bounds.maxX - 8, bounds.minX + 7 + offset)
            return CGRect(x: x, y: bounds.midY - 7, width: 8, height: 14)
        }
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

        override func mouseDown(with event: NSEvent) {}

        override func mouseUp(with event: NSEvent) {
            guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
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
                if ink.width > 1, !spelling.removed.isEmpty {
                    let font = mark.typeface?.font ?? NSFont.systemFont(ofSize: max(8, min(28, ink.height * 0.72)))
                    ReviewVisuals.glyph(spelling.removed, center: NSPoint(x: ink.midX, y: ink.midY),
                                        font: font, color: .systemRed)
                }
                if let letterHint {
                    NSColor.controlBackgroundColor.withAlphaComponent(0.95).setFill()
                    NSBezierPath(roundedRect: letterHint, xRadius: 2, yRadius: 2).fill()
                    ReviewVisuals.glyph(String(spelling.preview.prefix(12)),
                                        center: NSPoint(x: letterHint.midX, y: letterHint.midY),
                                        font: Self.hintFont, color: .systemGreen)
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
            let title = NSMutableAttributedString(string: caption, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
            ])
            if let spelling = mark.annotation.spelling, let arrow = caption.range(of: " → ") {
                let originalLength = NSRange(caption.startIndex..<arrow.lowerBound, in: caption).length
                let replacementStart = NSRange(caption.startIndex..<arrow.upperBound, in: caption).length
                if !spelling.removed.isEmpty, spelling.offset + spelling.removed.utf16.count <= originalLength {
                    let red = NSRange(location: spelling.offset, length: spelling.removed.utf16.count)
                    title.addAttribute(.foregroundColor, value: NSColor.systemRed, range: red)
                }
                if !spelling.inserted.isEmpty, replacementStart + spelling.offset + spelling.inserted.utf16.count <= title.length {
                    let green = NSRange(location: replacementStart + spelling.offset, length: spelling.inserted.utf16.count)
                    title.addAttribute(.foregroundColor, value: NSColor.systemGreen, range: green)
                }
            }
            title.draw(in: NSRect(x: ink.minX + 7, y: ink.midY - 6, width: ink.width - 14, height: 14))
        }
    }

    private var display: [ReviewFloatingPanel] = []
    private var marks: [Mark] = []
    private var hovered: Mark?
    private let preview = ReviewHoverPreview()

    func anchoredMarks(spelling: [EditorAnnotation], suggestions: [EditorAnnotation], near editor: CGRect) -> [Mark] {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(editor) }) else { return [] }
        let surface = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let height: CGFloat = 23
        let left = max(surface.minX, min(editor.minX, surface.maxX - 78))
        let above = editor.maxY + 4
        let y = above + height <= surface.maxY ? above : max(surface.minY, editor.minY - height - 4)
        let available = min(surface.maxX - left, max(186, min(editor.width, 480)))
        let candidates = spelling.prefix(1) + suggestions.prefix(1) + spelling.dropFirst().prefix(2) + suggestions.dropFirst().prefix(1)
        let selected = candidates.prefix(max(1, min(4, Int((available + 5) / 72))))
        let maximumWidth = (available - CGFloat(max(0, selected.count - 1)) * 5) / CGFloat(max(1, selected.count))
        var x = left
        return selected.compactMap { annotation in
            let source = annotation.original.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let caption: String
            if annotation.spelling != nil {
                caption = String(source.prefix(16)) + " → " + String(annotation.replacement.prefix(16))
            } else {
                caption = String(source.prefix(24)) + (source.count > 24 ? "…" : "")
            }
            guard !caption.isEmpty else { return nil }
            let measured = ceil((caption as NSString).size(withAttributes: [.font: font]).width) + 15
            let width = min(max(measured, 35), min(166, maximumWidth))
            guard x + width <= left + available else { return nil }
            defer { x += width + 5 }
            return Mark(annotation: annotation, bounds: CGRect(x: x, y: y, width: width, height: height), caption: caption)
        }
    }

    func show(_ newMarks: [Mark], select: @escaping (Mark) -> Void) {
        guard marks != newMarks else { return }
        clear()
        marks = newMarks
        for mark in marks {
            if mark.caption == nil, let label = mark.annotation.spellingPreview {
                if mark.annotation.spelling?.removed.isEmpty == false {
                    place(mark, frame: mark.bounds, hint: nil, interactive: false, select: select)
                }
                if mark.showsLetterHint {
                    let hint = previewBounds(label, over: mark.bounds)
                    place(mark, frame: hint, hint: hint, interactive: true, select: select)
                }
            } else if mark.caption == nil {
                let touch = CGRect(x: mark.bounds.minX - 3, y: mark.bounds.minY - 5, width: mark.bounds.width + 6, height: 13)
                place(mark, frame: touch, hint: nil, interactive: true, select: select)
            } else {
                place(mark, frame: mark.bounds, hint: nil, interactive: true, select: select)
            }
        }
    }

    func clear() {
        hovered = nil
        preview.hide()
        display.forEach { $0.orderOut(nil) }
        display = []
        marks = []
    }

    private func place(_ mark: Mark, frame: CGRect, hint: CGRect?, interactive: Bool, select: @escaping (Mark) -> Void) {
        let ink = hint == nil ? mark.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY) : .zero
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

    private func previewBounds(_ label: String, over rect: CGRect) -> CGRect {
        let size = (String(label.prefix(12)) as NSString).size(withAttributes: [.font: MarkView.hintFont])
        let width = max(8, ceil(size.width) + 6)
        let limits = NSScreen.screens.first { $0.frame.intersects(rect) }?.visibleFrame ?? rect.insetBy(dx: -width, dy: -10)
        return CGRect(x: min(max(limits.minX, rect.midX - width / 2), limits.maxX - width),
                      y: min(rect.maxY - 1, limits.maxY - ceil(size.height)),
                      width: width, height: ceil(size.height))
    }
}
