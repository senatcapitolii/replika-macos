import AppKit

class InteractiveTextView: NSTextView {
    private struct FallingLetter {
        let visual: ReviewVisuals.LetterFall
        let started: TimeInterval
        let hiddenRange: NSRange
    }

    var reduceMotion = false
    private var reviewEnabled = false
    private var spelling: [EditorAnnotation] = []
    private var improvements: [EditorAnnotation] = []
    private var spellingTask: Task<Void, Never>?
    private var tracking: NSTrackingArea?
    private var hovered: EditorAnnotation?
    private let preview = ReviewHoverPreview()
    private var fall: FallingLetter?
    private var fallTask: Task<Void, Never>?

    func updateReview(enabled: Bool, improvements: [EditorAnnotation]) {
        if reviewEnabled != enabled {
            reviewEnabled = enabled
            textContainerInset = NSSize(width: 0, height: enabled ? 7 : 0)
            if enabled {
                checkSpelling()
            } else {
                spellingTask?.cancel()
                spelling = []
                finishFall()
            }
            updateTrackingAreas()
            needsDisplay = true
        }
        let available = enabled ? improvements : []
        if self.improvements != available {
            self.improvements = available
            updateHover(nil)
            needsDisplay = true
        }
    }

    func reviewTextChanged() {
        updateHover(nil)
        spelling = []
        improvements = []
        finishFall()
        checkSpelling()
    }

    override func didChangeText() {
        reviewTextChanged()
        super.didChangeText()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        super.updateTrackingAreas()
        if reviewEnabled {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { updateHover(nil) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        inspectHover(event)
        super.mouseEntered(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        inspectHover(event)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        updateHover(nil)
        super.mouseExited(with: event)
    }

    private func inspectHover(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let visible = reviewEnabled && isEditable && !hasMarkedText() && window?.isVisible == true
        updateHover(visible ? style(at: point) : nil)
    }

    private func updateHover(_ annotation: EditorAnnotation?) {
        guard hovered != annotation else { return }
        hovered = annotation
        preview.update(annotation, at: NSEvent.mouseLocation)
        needsDisplay = true
    }

    private func checkSpelling() {
        spellingTask?.cancel()
        guard reviewEnabled, !hasMarkedText() else { return }
        let draft = string
        spellingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let self, string == draft, !hasMarkedText() else { return }
            spelling = LiveReview.spelling(in: draft, tag: spellCheckerDocumentTag)
            recolorText()
        }
    }

    private func recolorText() {
        guard let layoutManager else { return }
        let length = string.utf16.count
        if length > 0 {
            layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
            for annotation in spelling where annotation.spelling?.removed.isEmpty == false &&
                                            NSMaxRange(annotation.changedRange) <= length {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.systemRed,
                                                    forCharacterRange: annotation.changedRange)
            }
            if let fall, fall.hiddenRange.length > 0, NSMaxRange(fall.hiddenRange) <= length {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: fall.hiddenRange)
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard reviewEnabled else { return }
        for annotation in improvements {
            for rect in rectangles(for: annotation.changedRange) where rect.insetBy(dx: 0, dy: -4).intersects(dirtyRect) {
                ReviewVisuals.wave(from: rect.minX, to: rect.maxX, y: rect.maxY - 1, active: hovered == annotation)
            }
        }
        for annotation in spelling {
            guard let label = annotation.spellingPreview,
                  let anchor = rectangles(for: annotation.changedRange).first else { continue }
            let frame = previewFrame(label, over: anchor)
            guard frame.intersects(dirtyRect) else { continue }
            NSColor.controlBackgroundColor.withAlphaComponent(0.95).setFill()
            NSBezierPath(roundedRect: frame, xRadius: 2, yRadius: 2).fill()
            ReviewVisuals.glyph(String(label.prefix(12)), center: center(of: frame),
                                font: previewFont, color: .systemGreen)
        }
        if let fall {
            let progress = (ProcessInfo.processInfo.systemUptime - fall.started) / ReviewVisuals.duration
            fall.visual.draw(progress: progress, flipped: true)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if reviewEnabled, isEditable, !hasMarkedText() {
            for annotation in spelling {
                guard let label = annotation.spellingPreview,
                      let rect = rectangles(for: annotation.changedRange).first,
                      previewFrame(label, over: rect).insetBy(dx: -2, dy: -1).contains(point) else { continue }
                apply(annotation, letterAt: rect)
                return
            }
            if let annotation = style(at: point) {
                if annotation.applies(onClickCount: event.clickCount) {
                    apply(annotation)
                } else {
                    updateHover(annotation)
                }
                return
            }
        }
        super.mouseDown(with: event)
    }

    private func style(at point: NSPoint) -> EditorAnnotation? {
        improvements.first { annotation in
            rectangles(for: annotation.changedRange).contains { rect in
                NSRect(x: rect.minX - 3, y: rect.maxY - 9, width: rect.width + 6, height: 15).contains(point)
            }
        }
    }

    private func rectangles(for range: NSRange) -> [NSRect] {
        guard let layoutManager, let textContainer, range.length > 0, NSMaxRange(range) <= string.utf16.count else { return [] }
        let origin = textContainerOrigin
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        layoutManager.ensureLayout(forGlyphRange: glyphs)
        var result: [NSRect] = []
        layoutManager.enumerateEnclosingRects(
            forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer
        ) { rect, _ in
            result.append(rect.offsetBy(dx: origin.x, dy: origin.y))
        }
        return result
    }

    private var previewFont: NSFont {
        .systemFont(ofSize: max(8, min(9, (font?.pointSize ?? 14) * 0.62)), weight: .semibold)
    }

    private func previewFrame(_ label: String, over rect: NSRect) -> NSRect {
        let size = (String(label.prefix(12)) as NSString).size(withAttributes: [.font: previewFont])
        let width = ceil(size.width) + 4
        let x = min(max(0, rect.midX - width / 2), max(0, bounds.width - width))
        return NSRect(x: x, y: max(0, rect.minY - ceil(size.height) + 2), width: width, height: ceil(size.height))
    }

    private func apply(_ annotation: EditorAnnotation, letterAt rect: NSRect? = nil) {
        updateHover(nil)
        let source = string as NSString
        guard isEditable, !hasMarkedText(), NSMaxRange(annotation.range) <= source.length,
              source.substring(with: annotation.range) == annotation.original else { return }
        window?.makeFirstResponder(self)
        insertText(annotation.replacement, replacementRange: annotation.range)
        if let rect, let edit = annotation.spelling, edit.isSingleLetterEdit, !reduceMotion {
            let replaced = NSRange(location: annotation.range.location, length: annotation.replacement.utf16.count)
            let revised = string as NSString
            guard NSMaxRange(replaced) <= revised.length, revised.substring(with: replaced) == annotation.replacement else { return }
            let hidden = NSRange(location: annotation.range.location + edit.offset, length: edit.inserted.utf16.count)
            let landing = rectangles(for: hidden).first ?? rect
            let visual = ReviewVisuals.LetterFall(outgoing: edit.removed, incoming: edit.inserted,
                                                  start: center(of: previewFrame(edit.preview, over: rect)),
                                                  landing: center(of: landing), pointSize: font?.pointSize ?? 14)
            fall = FallingLetter(visual: visual, started: ProcessInfo.processInfo.systemUptime, hiddenRange: hidden)
            recolorText()
            fallTask = Task { [weak self] in
                while !Task.isCancelled, let self, let fall,
                      ProcessInfo.processInfo.systemUptime - fall.started < ReviewVisuals.duration {
                    needsDisplay = true
                    try? await Task.sleep(for: .milliseconds(16))
                }
                if !Task.isCancelled { self?.finishFall() }
            }
        }
    }

    private func finishFall() {
        fallTask?.cancel()
        fallTask = nil
        fall = nil
        recolorText()
    }

    private func center(of rect: NSRect) -> NSPoint {
        NSPoint(x: rect.midX, y: rect.midY)
    }
}
