import SwiftUI

struct BubbleAnchor {
    var x: CGFloat = 44
    var isBelow = true

    static func placement(around anchor: CGRect, size: CGSize, in usable: CGRect,
                          preferBelow: Bool) -> (frame: CGRect, tail: BubbleAnchor) {
        let below = anchor.minY - 3 - size.height
        let above = anchor.maxY + 3
        let isBelow = preferBelow || below >= usable.minY || above + size.height > usable.maxY
        let x = min(max(anchor.midX - size.width / 2, usable.minX), max(usable.minX, usable.maxX - size.width))
        let y = min(max(isBelow ? below : above, usable.minY), max(usable.minY, usable.maxY - size.height))
        let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        return (frame, BubbleAnchor(x: anchor.midX - x, isBelow: isBelow))
    }
}

struct MessageBubble: Shape {
    static let tailHeight: CGFloat = 10
    let anchor: BubbleAnchor

    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = 17
        let halfTail: CGFloat = 9
        let top = Self.tailHeight
        let x = min(max(anchor.x, radius + halfTail + 1), rect.width - radius - halfTail - 1)
        let right = rect.width
        let bottom = rect.height
        var path = Path()
        path.move(to: CGPoint(x: radius, y: top))
        path.addLine(to: CGPoint(x: x - halfTail, y: top))
        path.addLine(to: CGPoint(x: x - 1, y: 1))
        path.addQuadCurve(to: CGPoint(x: x + 1, y: 1), control: CGPoint(x: x, y: -1))
        path.addLine(to: CGPoint(x: x + halfTail, y: top))
        path.addLine(to: CGPoint(x: right - radius, y: top))
        path.addQuadCurve(to: CGPoint(x: right, y: top + radius), control: CGPoint(x: right, y: top))
        path.addLine(to: CGPoint(x: right, y: bottom - radius))
        path.addQuadCurve(to: CGPoint(x: right - radius, y: bottom), control: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: radius, y: bottom))
        path.addQuadCurve(to: CGPoint(x: 0, y: bottom - radius), control: CGPoint(x: 0, y: bottom))
        path.addLine(to: CGPoint(x: 0, y: top + radius))
        path.addQuadCurve(to: CGPoint(x: radius, y: top), control: CGPoint(x: 0, y: top))
        path.closeSubpath()
        return anchor.isBelow ? path : path.applying(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bottom))
    }
}
