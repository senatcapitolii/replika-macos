import AppKit
import SwiftUI

@MainActor
final class InlineProgress {
    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 238, height: 34),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    private var hideTask: Task<Void, Never>?

    init() {
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    func showProcessing(_ message: String, at cursor: NSPoint) {
        present(at: NSRect(origin: cursor, size: .zero), size: NSSize(width: 42, height: 36)) {
            ProcessingSparkles()
                .accessibilityLabel(message)
        }
    }

    func show(_ message: String, bounds: NSRect?, icon: String, rightToLeft: Bool) {
        present(at: bounds ?? NSRect(origin: NSEvent.mouseLocation, size: .zero), size: NSSize(width: 272, height: 44)) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(.secondary)
                Text(message).lineLimit(2).truncationMode(.tail)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 11)
            .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
        }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.hide() }
        }
    }

    private func present<Content: View>(at anchor: NSRect, size: NSSize, @ViewBuilder content: () -> Content) {
        hideTask?.cancel()
        let location = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(location) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame.insetBy(dx: 6, dy: 6) else { return }
        let x = min(max(location.x - size.width / 2, visible.minX), visible.maxX - size.width)
        let above = anchor.maxY + 8
        let preferredY = above + size.height <= visible.maxY ? above : anchor.minY - size.height - 8
        let y = min(max(preferredY, visible.minY), visible.maxY - size.height)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: false)

        panel.contentView = NSHostingView(rootView:
            content()
                .frame(width: size.width, height: size.height)
                .background(.regularMaterial, in: .rect(cornerRadius: 10))
        )
        panel.orderFrontRegardless()
        panel.invalidateShadow()
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        panel.orderOut(nil)
    }
}

private struct ProcessingSparkles: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.3) * 2 * .pi / 1.3
            ZStack {
                star(size: 17, phase: phase).offset(x: 3, y: -2)
                star(size: 8, phase: phase + 2).offset(x: -10, y: -6)
                star(size: 6, phase: phase + 4).offset(x: 9, y: 9)
            }
            .foregroundStyle(scheme == .dark ? Color(red: 0.45, green: 0.85, blue: 0.73) : Color(red: 0.04, green: 0.4, blue: 0.32))
        }
        .accessibilityElement(children: .ignore)
    }

    private func star(size: CGFloat, phase: Double) -> some View {
        let pulse = reduceMotion ? 0 : (sin(phase) + 1) / 2
        return Image(systemName: "sparkle")
            .font(.system(size: size, weight: .semibold))
            .scaleEffect(0.8 + 0.25 * pulse)
            .opacity(0.55 + 0.45 * pulse)
    }
}
