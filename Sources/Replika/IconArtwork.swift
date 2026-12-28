import AppKit

enum IconArtwork {
    static func menuImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 21), flipped: false) { rect in
            drawMark(in: rect.insetBy(dx: 0.5, dy: 0.25), color: .black)
            return true
        }
        image.isTemplate = true
        return image
    }

    static func writeAppIcon(to url: URL) throws {
        let representations = [
            ("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128),
            ("ic08", 256), ("ic09", 512), ("ic10", 1024)
        ]
        var records = Data()
        for (type, pixels) in representations {
            let png = try renderPNG(pixels: pixels)
            records.append(recordHeader(type, bytes: png.count))
            records.append(png)
        }
        var icon = recordHeader("icns", bytes: records.count)
        icon.append(records)
        try icon.write(to: url)
    }

    private static func recordHeader(_ type: String, bytes: Int) -> Data {
        var length = UInt32(bytes + 8).bigEndian
        var header = Data(type.utf8)
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
        return header
    }

    private static func renderPNG(pixels: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw CocoaError(.fileWriteUnknown)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        drawAppIcon(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return png
    }

    private static func drawAppIcon(in rect: NSRect) {
        let icon = rect.insetBy(dx: rect.width * 0.085, dy: rect.height * 0.085)
        let background = NSBezierPath(roundedRect: icon, xRadius: icon.width * 0.23, yRadius: icon.height * 0.23)
        NSColor(calibratedRed: 0.025, green: 0.23, blue: 0.20, alpha: 1).setFill()
        background.fill()
        let gradient = NSGradient(
            starting: NSColor(calibratedRed: 0.06, green: 0.43, blue: 0.37, alpha: 1),
            ending: NSColor(calibratedRed: 0.015, green: 0.245, blue: 0.23, alpha: 1)
        )
        gradient?.draw(in: background, angle: -60)
        drawMark(
            in: icon.insetBy(dx: icon.width * 0.155, dy: icon.height * 0.155),
            color: NSColor(calibratedRed: 0.90, green: 1, blue: 0.96, alpha: 1)
        )
    }

    private static func drawMark(in rect: NSRect, color: NSColor) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let length = min(rect.width, rect.height)
        let transform = NSAffineTransform()
        transform.translateX(by: rect.midX - length / 2, yBy: rect.midY - length / 2)
        transform.scale(by: length / 24)
        transform.concat()
        color.setFill()
        color.setStroke()

        sparkle(x: 15.8, y: 15.1, radius: 6.7).fill()
        sparkle(x: 5.8, y: 18.8, radius: 3.3).fill()
        sparkle(x: 19.6, y: 5.3, radius: 2.8).fill()

        let pencil = NSBezierPath()
        pencil.move(to: NSPoint(x: 2.9, y: 2.8))
        pencil.line(to: NSPoint(x: 3.7, y: 5.9))
        pencil.line(to: NSPoint(x: 8.8, y: 11.0))
        pencil.curve(to: NSPoint(x: 11.0, y: 8.8), controlPoint1: NSPoint(x: 10.0, y: 12.2), controlPoint2: NSPoint(x: 12.2, y: 10.0))
        pencil.line(to: NSPoint(x: 5.9, y: 3.7))
        pencil.close()
        pencil.lineWidth = 1.55
        pencil.lineCapStyle = .round
        pencil.lineJoinStyle = .round
        pencil.stroke()
    }

    private static func sparkle(x: CGFloat, y: CGFloat, radius: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        let inset = radius * 0.21
        path.move(to: NSPoint(x: x, y: y + radius))
        path.curve(to: NSPoint(x: x + radius, y: y),
                   controlPoint1: NSPoint(x: x + inset, y: y + inset),
                   controlPoint2: NSPoint(x: x + inset, y: y + inset))
        path.curve(to: NSPoint(x: x, y: y - radius),
                   controlPoint1: NSPoint(x: x + inset, y: y - inset),
                   controlPoint2: NSPoint(x: x + inset, y: y - inset))
        path.curve(to: NSPoint(x: x - radius, y: y),
                   controlPoint1: NSPoint(x: x - inset, y: y - inset),
                   controlPoint2: NSPoint(x: x - inset, y: y - inset))
        path.curve(to: NSPoint(x: x, y: y + radius),
                   controlPoint1: NSPoint(x: x - inset, y: y + inset),
                   controlPoint2: NSPoint(x: x - inset, y: y + inset))
        path.close()
        return path
    }
}
