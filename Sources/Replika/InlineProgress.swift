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

    func show(_ message: String, bounds: NSRect?, icon: String? = nil, rightToLeft: Bool) {
        hideTask?.cancel()
        let anchor = bounds ?? NSRect(origin: NSEvent.mouseLocation, size: .zero)
        let location = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(location) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame.insetBy(dx: 6, dy: 6) else { return }
        let size = panel.frame.size
        let x = min(max(location.x - size.width / 2, visible.minX), visible.maxX - size.width)
        let above = anchor.maxY + 8
        let preferredY = above + size.height <= visible.maxY ? above : anchor.minY - size.height - 8
        let y = min(max(preferredY, visible.minY), visible.maxY - size.height)
        panel.setFrameOrigin(NSPoint(x: x, y: y))

        panel.contentView = NSHostingView(rootView:
            HStack(spacing: 8) {
                if let icon {
                    Image(systemName: icon).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(message).lineLimit(1).truncationMode(.tail)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 11)
            .frame(width: size.width, height: size.height)
            .background(.regularMaterial, in: .rect(cornerRadius: 10))
            .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
        )
        panel.orderFrontRegardless()
        panel.invalidateShadow()

        if icon != nil {
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2.5))
                if !Task.isCancelled { self?.hide() }
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        panel.orderOut(nil)
    }
}
