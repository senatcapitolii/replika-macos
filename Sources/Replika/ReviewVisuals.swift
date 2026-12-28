import AppKit

@MainActor
enum ReviewVisuals {
    static let duration = 0.34

    struct Typeface: Equatable, Sendable {
        let name: String
        let pointSize: CGFloat

        @MainActor
        var font: NSFont { NSFont(name: name, size: pointSize) ?? .systemFont(ofSize: pointSize) }
    }

    static func wave(from left: CGFloat, to right: CGFloat, y: CGFloat, active: Bool) {
        guard right > left else { return }
        let path = NSBezierPath()
        path.move(to: NSPoint(x: left, y: y))
        for x in stride(from: left + 0.75, to: right, by: 0.75) {
            path.line(to: NSPoint(x: x, y: y + sin((x - left) * 1.11) * 1.1))
        }
        path.line(to: NSPoint(x: right, y: y))
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.lineWidth = active ? 1.8 : 1.4
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let yellow = dark ? NSColor.systemYellow : NSColor(srgbRed: 0.71, green: 0.46, blue: 0.03, alpha: 1)
        yellow.setStroke()
        path.stroke()
    }

    static func glyph(_ text: String, center: NSPoint, font: NSFont, color: NSColor, opacity: CGFloat = 1) {
        guard !text.isEmpty, opacity > 0 else { return }
        let glyph = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color.withAlphaComponent(opacity)])
        let size = glyph.size()
        glyph.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    struct LetterFall {
        let outgoing: String
        let incoming: String
        let start: NSPoint
        let landing: NSPoint
        let pointSize: CGFloat

        @MainActor
        func draw(progress: CGFloat, flipped: Bool) {
            let fraction = min(max(progress, 0), 1)
            let fall = fraction * fraction
            let down: CGFloat = flipped ? 1 : -1
            let leaving = NSPoint(x: landing.x, y: landing.y + down * 16 * fall)
            let arriving = NSPoint(x: start.x + (landing.x - start.x) * fall,
                                   y: start.y + (landing.y - start.y) * fall)
            let font = NSFont.systemFont(ofSize: pointSize)
            let arrivalFont = NSFont.systemFont(ofSize: 9 + (pointSize - 9) * fall, weight: .medium)
            ReviewVisuals.glyph(outgoing, center: leaving, font: font, color: .systemRed, opacity: 1 - fraction)
            ReviewVisuals.glyph(incoming, center: arriving, font: arrivalFont, color: .systemGreen)
        }
    }

    static func proposalFrame(size: NSSize, pointer: NSPoint, visible: CGRect) -> CGRect {
        let usable = visible.insetBy(dx: 7, dy: 7)
        let width = min(size.width, usable.width)
        let height = min(size.height, usable.height)
        let below = pointer.y - height - 13
        let y = below >= usable.minY ? below : min(pointer.y + 13, usable.maxY - height)
        return CGRect(x: min(max(pointer.x + 8, usable.minX), usable.maxX - width),
                      y: max(usable.minY, y), width: width, height: height)
    }
}

@MainActor
final class ReviewFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect, interactive: Bool, shadow: Bool = false) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = shadow
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = !interactive
        acceptsMouseMovedEvents = interactive
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle, .transient]
    }
}

@MainActor
final class ReviewHoverPreview {
    private var panel: ReviewFloatingPanel?
    private var annotation: EditorAnnotation?

    func update(_ next: EditorAnnotation?, at pointer: NSPoint) {
        guard annotation != next else { return }
        hide()
        guard let next, let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let width = min(324, screen.visibleFrame.width - 14)
        let font = NSFont.systemFont(ofSize: 13)
        let text = NSAttributedString(string: next.replacement, attributes: [.font: font])
        let measured = text.boundingRect(with: NSSize(width: width - 24, height: screen.visibleFrame.height),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        let size = NSSize(width: width, height: max(32, ceil(measured) + 20))
        let frame = ReviewVisuals.proposalFrame(size: size, pointer: pointer, visible: screen.visibleFrame)
        let window = ReviewFloatingPanel(frame: frame, interactive: false, shadow: true)
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 8
        background.layer?.masksToBounds = true
        let label = NSTextField(wrappingLabelWithString: next.replacement)
        label.font = font
        label.textColor = .labelColor
        label.frame = NSRect(x: 12, y: 9, width: frame.width - 24, height: frame.height - 18)
        label.maximumNumberOfLines = 0
        background.addSubview(label)
        window.contentView = background
        annotation = next
        panel = window
        window.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        annotation = nil
    }
}

@MainActor
final class ReviewLetterEffect {
    private final class FallingView: NSView {
        let letters: ReviewVisuals.LetterFall
        var progress: CGFloat = 0 { didSet { needsDisplay = true } }

        init(letters: ReviewVisuals.LetterFall) {
            self.letters = letters
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            letters.draw(progress: progress, flipped: false)
        }
    }

    private var panel: ReviewFloatingPanel?
    private var task: Task<Void, Never>?

    func play(_ edit: EditorAnnotation.SpellingEdit, at bounds: CGRect, typeface: ReviewVisuals.Typeface?) {
        stop()
        guard edit.isSingleLetterEdit, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let canvas = bounds.insetBy(dx: -16, dy: -25)
        let landing = NSPoint(x: bounds.midX - canvas.minX, y: bounds.midY - canvas.minY)
        let start = NSPoint(x: landing.x, y: bounds.maxY - canvas.minY + 5)
        let letters = ReviewVisuals.LetterFall(outgoing: edit.removed, incoming: edit.inserted, start: start,
                                               landing: landing, pointSize: typeface?.pointSize ?? max(9, min(28, bounds.height * 0.72)))
        let view = FallingView(letters: letters)
        let panel = ReviewFloatingPanel(frame: canvas, interactive: false)
        panel.contentView = view
        self.panel = panel
        panel.orderFrontRegardless()
        let started = ProcessInfo.processInfo.systemUptime
        task = Task { [weak self, weak view] in
            while !Task.isCancelled, let view {
                let progress = (ProcessInfo.processInfo.systemUptime - started) / ReviewVisuals.duration
                if progress >= 1 { break }
                view.progress = progress
                try? await Task.sleep(for: .milliseconds(16))
            }
            if !Task.isCancelled { self?.stop() }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
