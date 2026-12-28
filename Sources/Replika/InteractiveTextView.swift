import AppKit
import SwiftUI

class InteractiveTextView: NSTextView {
    var replacementTitle = ""
    var reduceMotion = false
    private var reviewEnabled = false
    private var spelling: [EditorAnnotation] = []
    private var improvements: [EditorAnnotation] = []
    private var spellingTask: Task<Void, Never>?
    private var shimmerTask: Task<Void, Never>?
    private var shimmerStart: TimeInterval?
    private let proposal = NSPopover()

    func updateReview(enabled: Bool, improvements: [EditorAnnotation]) {
        if reviewEnabled != enabled {
            reviewEnabled = enabled
            textContainerInset = NSSize(width: 0, height: enabled ? 7 : 0)
            if enabled {
                checkSpelling()
            } else {
                spellingTask?.cancel()
                spelling = []
                proposal.close()
            }
            needsDisplay = true
        }
        let available = enabled ? improvements : []
        if self.improvements != available {
            proposal.close()
            self.improvements = available
            animateImprovements()
        }
    }

    func reviewTextChanged() {
        proposal.close()
        spelling = []
        improvements = []
        animateImprovements()
        checkSpelling()
    }

    override func didChangeText() {
        reviewTextChanged()
        super.didChangeText()
    }

    private func checkSpelling() {
        spellingTask?.cancel()
        guard reviewEnabled, !hasMarkedText() else { return }
        let draft = string
        spellingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let self, string == draft, !hasMarkedText() else { return }
            spelling = LiveReview.spelling(in: draft, tag: spellCheckerDocumentTag)
            needsDisplay = true
        }
    }

    private func animateImprovements() {
        shimmerTask?.cancel()
        shimmerStart = nil
        needsDisplay = true
        guard !improvements.isEmpty, !reduceMotion else { return }
        shimmerStart = ProcessInfo.processInfo.systemUptime
        shimmerTask = Task { [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self else { return }
                needsDisplay = true
            }
            self?.shimmerStart = nil
            self?.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard reviewEnabled else { return }
        for annotation in improvements {
            drawShimmer(over: rectangles(for: annotation.changedRange), dirtyRect: dirtyRect)
        }
        for annotation in spelling {
            guard let preview = annotation.spellingPreview else { continue }
            for (index, rect) in rectangles(for: annotation.changedRange).enumerated() where rect.intersects(dirtyRect) {
                NSColor.systemRed.withAlphaComponent(0.18).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
                NSColor.systemRed.setFill()
                NSRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 1.5).fill()
                if index == 0 { drawSpellingPreview(preview, over: rect) }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if reviewEnabled, isEditable, !hasMarkedText() {
            for annotation in spelling {
                let rects = rectangles(for: annotation.changedRange)
                let overMark = rects.contains { $0.contains(point) }
                let overPreview = rects.first.map { previewFrame(annotation.spellingPreview ?? "", over: $0).contains(point) } ?? false
                if overMark || overPreview {
                    apply(annotation)
                    return
                }
            }
            for annotation in improvements {
                if let anchor = rectangles(for: annotation.changedRange).first(where: { $0.contains(point) }) {
                    show(annotation, at: anchor)
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }

    private func rectangles(for range: NSRange) -> [NSRect] {
        guard let layoutManager, let textContainer, range.length > 0, NSMaxRange(range) <= string.utf16.count else { return [] }
        let origin = textContainerOrigin
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        layoutManager.ensureLayout(forGlyphRange: glyphs)
        var result: [NSRect] = []
        layoutManager.enumerateEnclosingRects(
            forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
            in: textContainer
        ) { rect, _ in
            result.append(rect.offsetBy(dx: origin.x, dy: origin.y))
        }
        return result
    }

    private func spellingLabel(_ preview: String) -> NSAttributedString {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSAttributedString(string: String(preview.prefix(16)), attributes: [
            .foregroundColor: dark ? NSColor(srgbRed: 0.51, green: 0.94, blue: 0.65, alpha: 1)
                : NSColor(srgbRed: 0.02, green: 0.39, blue: 0.19, alpha: 1),
            .font: NSFont.systemFont(ofSize: max(8, min(9, (font?.pointSize ?? 14) * 0.62)), weight: .semibold)
        ])
    }

    private func previewFrame(_ preview: String, over rect: NSRect) -> NSRect {
        let size = spellingLabel(preview).size()
        let width = ceil(size.width) + 4
        let x = min(max(0, rect.midX - width / 2), max(0, bounds.width - width))
        return NSRect(x: x, y: max(0, rect.minY - ceil(size.height) + 2), width: width, height: ceil(size.height))
    }

    private func drawSpellingPreview(_ preview: String, over rect: NSRect) {
        let frame = previewFrame(preview, over: rect)
        NSColor.controlBackgroundColor.withAlphaComponent(0.96).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 2, yRadius: 2).fill()
        spellingLabel(preview).draw(at: NSPoint(x: frame.minX + 2, y: frame.minY))
    }

    private func drawShimmer(over rects: [NSRect], dirtyRect: NSRect) {
        let totalWidth = rects.reduce(0) { $0 + $1.width }
        let phase = shimmerStart.map { (ProcessInfo.processInfo.systemUptime - $0) / 0.95 }
        let gradient = NSGradient(colors: [.clear, NSColor.systemYellow.withAlphaComponent(0.55), .clear])
        let rightToLeft = baseWritingDirection == .rightToLeft
        var offset: CGFloat = 0
        for rect in rects {
            defer { offset += rect.width }
            guard rect.intersects(dirtyRect) else { continue }
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0, dy: 1), xRadius: 2, yRadius: 2)
            NSColor.systemYellow.withAlphaComponent(0.22).setFill()
            path.fill()
            if let phase, phase <= 1 {
                let travel = (totalWidth + 48) * phase - 24 - offset
                let center = rightToLeft ? rect.maxX - travel : rect.minX + travel
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                gradient?.draw(from: NSPoint(x: center - 24, y: rect.midY),
                               to: NSPoint(x: center + 24, y: rect.midY), options: [])
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }

    private func show(_ annotation: EditorAnnotation, at anchor: NSRect) {
        let content = VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                Text(annotation.replacement)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 96)
            Button(replacementTitle) { [weak self] in self?.apply(annotation) }
        }
        .padding(12)
        .frame(width: 280)
        proposal.behavior = .transient
        proposal.contentViewController = NSHostingController(rootView: content)
        proposal.show(relativeTo: anchor, of: self, preferredEdge: .maxY)
    }

    private func apply(_ annotation: EditorAnnotation) {
        proposal.close()
        let source = string as NSString
        guard isEditable, !hasMarkedText(), NSMaxRange(annotation.range) <= source.length,
              source.substring(with: annotation.range) == annotation.original else { return }
        window?.makeFirstResponder(self)
        insertText(annotation.replacement, replacementRange: annotation.range)
    }
}
