import AppKit

@MainActor
final class ExternalReviewOverlay {
    struct Mark: Equatable {
        let annotation: EditorAnnotation
        let bounds: CGRect
        let offset: CGFloat
        let totalWidth: CGFloat
        var caption: String? = nil
    }

    private final class Floating: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class HitButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class MarkView: NSView {
        private let mark: Mark
        private let ink: NSRect
        private let preview: NSRect?
        private let label: NSAttributedString?
        private let clicked: () -> Void
        var phase: CGFloat? {
            didSet { needsDisplay = true }
        }

        init(mark: Mark, ink: NSRect, preview: NSRect?, label: NSAttributedString?, action: @escaping () -> Void) {
            self.mark = mark
            self.ink = ink
            self.preview = preview
            self.label = label
            clicked = action
            super.init(frame: .zero)
            setAccessibilityRole(.button)
            setAccessibilityLabel(mark.annotation.replacement)
        }

        required init?(coder: NSCoder) { nil }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {}

        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { clicked() }
        }

        override func accessibilityPerformPress() -> Bool {
            clicked()
            return true
        }

        override func draw(_ dirtyRect: NSRect) {
            let spelling = mark.annotation.spellingPreview != nil
            let path = NSBezierPath(roundedRect: ink, xRadius: 2, yRadius: 2)
            if mark.caption != nil {
                NSColor.controlBackgroundColor.withAlphaComponent(0.97).setFill()
                path.fill()
            }
            (spelling ? NSColor.systemRed.withAlphaComponent(0.17) : NSColor.systemYellow.withAlphaComponent(0.23)).setFill()
            path.fill()
            if spelling {
                NSColor.systemRed.setFill()
                NSRect(x: ink.minX, y: ink.minY, width: ink.width, height: 1.5).fill()
            } else if let phase {
                let center = ink.minX + (mark.totalWidth + 42) * phase - 21 - mark.offset
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSGradient(colors: [.clear, NSColor.systemYellow.withAlphaComponent(0.65), .clear])?.draw(
                    from: NSPoint(x: center - 21, y: ink.midY), to: NSPoint(x: center + 21, y: ink.midY), options: []
                )
                NSGraphicsContext.restoreGraphicsState()
            }
            if let label, let preview {
                NSColor.controlBackgroundColor.withAlphaComponent(0.96).setFill()
                NSBezierPath(roundedRect: preview, xRadius: 3, yRadius: 3).fill()
                label.draw(at: NSPoint(x: preview.minX + 3, y: preview.minY))
            }
            if let caption = mark.caption {
                let font = NSFont.systemFont(ofSize: 11, weight: .medium)
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byTruncatingTail
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
                ]
                let title = NSMutableAttributedString(string: caption, attributes: attributes)
                if spelling, let arrow = caption.range(of: " → ") {
                    let original = NSRange(caption.startIndex..<arrow.lowerBound, in: caption)
                    let correction = NSRange(arrow.upperBound..<caption.endIndex, in: caption)
                    title.addAttribute(.foregroundColor, value: NSColor.systemRed, range: original)
                    title.addAttribute(.foregroundColor, value: NSColor.systemGreen, range: correction)
                }
                title.draw(in: NSRect(x: ink.minX + 7, y: ink.midY - 7, width: ink.width - 14, height: 14))
            }
        }
    }

    private var display: [(Floating, MarkView)] = []
    private var marks: [Mark] = []
    private var animation: Task<Void, Never>?
    private var proposal: Floating?
    private var apply: (() -> Void)?
    private var outsideClick: Any?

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
            if annotation.spellingPreview != nil {
                caption = String(source.prefix(16)) + " → " + String(annotation.replacement.prefix(16))
            } else {
                caption = String(source.prefix(24)) + (source.count > 24 ? "…" : "")
            }
            guard !caption.isEmpty else { return nil }
            let measured = ceil((caption as NSString).size(withAttributes: [.font: font]).width) + 15
            let width = min(max(measured, 35), min(166, maximumWidth))
            guard x + width <= left + available else { return nil }
            defer { x += width + 5 }
            let bounds = CGRect(x: x, y: y, width: width, height: height)
            return Mark(annotation: annotation, bounds: bounds, offset: 0, totalWidth: width, caption: caption)
        }
    }

    func show(_ newMarks: [Mark], select: @escaping (Mark) -> Void) {
        guard marks != newMarks else { return }
        let animate = newMarks.contains { mark in
            mark.annotation.spellingPreview == nil && !marks.contains { $0.annotation == mark.annotation }
        }
        clear()
        marks = newMarks
        for mark in newMarks {
            let label = mark.offset == 0 && mark.caption == nil ? mark.annotation.spellingPreview.map {
                NSAttributedString(string: String($0.prefix(16)), attributes: [
                    .foregroundColor: NSColor.systemGreen,
                    .font: NSFont.systemFont(ofSize: 9, weight: .semibold)
                ])
            } : nil
            let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: mark.bounds.midX, y: mark.bounds.midY)) }
            let preview = label.map {
                let size = $0.size()
                let width = max(8, ceil(size.width) + 6)
                let limits = screen?.visibleFrame ?? mark.bounds.insetBy(dx: -width, dy: -10)
                return NSRect(x: min(max(limits.minX, mark.bounds.midX - width / 2), limits.maxX - width),
                              y: min(mark.bounds.maxY - 1, limits.maxY - ceil(size.height)),
                              width: width, height: ceil(size.height))
            }
            let frame = preview.map { mark.bounds.union($0) } ?? mark.bounds
            let ink = mark.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let localPreview = preview?.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let panel = window(frame: frame, shadow: false)
            let view = MarkView(mark: mark, ink: ink, preview: localPreview, label: label) { select(mark) }
            view.toolTip = mark.caption == nil ? nil : mark.annotation.original + " → " + mark.annotation.replacement
            panel.contentView = view
            display.append((panel, view))
            panel.orderFrontRegardless()
        }
        if animate, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let started = ProcessInfo.processInfo.systemUptime
            animation = Task { [weak self] in
                for _ in 0..<28 {
                    guard !Task.isCancelled, let self else { return }
                    let phase = (ProcessInfo.processInfo.systemUptime - started) / 0.9
                    display.forEach { $0.1.phase = phase }
                    try? await Task.sleep(for: .milliseconds(33))
                }
                self?.display.forEach { $0.1.phase = nil }
            }
        }
    }

    func showProposal(for mark: Mark, title: String, action: @escaping () -> Void) {
        dismissProposal()
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(mark.bounds) }) else { return }
        let usable = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        let width: CGFloat = min(292, usable.width)
        let font = NSFont.systemFont(ofSize: 13)
        let text = NSAttributedString(string: mark.annotation.replacement, attributes: [.font: font])
        let measured = text.boundingRect(with: NSSize(width: width - 28, height: 900),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        let textHeight = min(108, max(24, ceil(measured) + 5))
        let height = textHeight + 53
        let x = min(max(usable.minX, mark.bounds.minX), usable.maxX - width)
        let below = mark.bounds.minY - height - 5
        let y = below >= usable.minY ? below : min(usable.maxY - height, mark.bounds.maxY + 5)
        let panel = window(frame: NSRect(x: x, y: y, width: width, height: height), shadow: true)
        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 9
        backdrop.layer?.masksToBounds = true

        let scroll = NSScrollView(frame: NSRect(x: 10, y: 42, width: width - 20, height: textHeight))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let preview = NSTextView(frame: scroll.contentView.bounds)
        preview.isEditable = false
        preview.isSelectable = false
        preview.drawsBackground = false
        preview.font = font
        preview.textColor = .labelColor
        preview.string = mark.annotation.replacement
        preview.isHorizontallyResizable = false
        preview.isVerticallyResizable = true
        preview.textContainer?.widthTracksTextView = true
        scroll.documentView = preview
        backdrop.addSubview(scroll)

        let button = HitButton(title: title, target: self, action: #selector(applyProposal))
        button.sizeToFit()
        button.frame.origin = NSPoint(x: width - button.frame.width - 10, y: 9)
        backdrop.addSubview(button)
        panel.contentView = backdrop
        apply = action
        proposal = panel
        panel.orderFrontRegardless()
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in DispatchQueue.main.async { self?.dismissProposal() }
        }
    }

    func dismissProposal() {
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        proposal?.orderOut(nil)
        proposal = nil
        apply = nil
    }

    func clear() {
        animation?.cancel()
        animation = nil
        dismissProposal()
        display.forEach { $0.0.orderOut(nil) }
        display = []
        marks = []
    }

    @objc private func applyProposal() {
        let action = apply
        dismissProposal()
        action?()
    }

    private func window(frame: NSRect, shadow: Bool) -> Floating {
        let panel = Floating(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = shadow
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle, .transient]
        return panel
    }
}
