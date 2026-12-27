import AppKit
import ViewerCore

/// The menu bar mark: a small vinyl record. Drawn as a bitmap in black and transparent, so macOS can tint it.
@MainActor
enum Glyph {
    static func menuBar(_ state: IconState) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        for scale in [1, 2, 3, 6] {
            if let bitmap = bitmap(points: 18, scale: scale, draw: { draw(state, in: $0) }) { image.addRepresentation(bitmap) }
        }
        image.isTemplate = true
        image.accessibilityDescription = switch state {
        case .normal: "Lastest.fm"
        case .paused: "Lastest.fm, paused"
        case .review: "Lastest.fm, plays to review"
        case .needsAction: "Lastest.fm, needs attention"
        }
        return image
    }

    private static func bitmap(points: Int, scale: Int, draw: (CGContext) -> Void) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: points * scale, pixelsHigh: points * scale,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { return nil }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        draw(context)
        rep.size = NSSize(width: points, height: points)
        return rep
    }

    /// In an 18 by 18 field, origin at the bottom left. Each state has its own outline, because at this size a
    /// difference in detail or in grey cannot be seen.
    private static func draw(_ state: IconState, in c: CGContext) {
        func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> CGRect { CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r) }
        func erase(_ body: () -> Void) { c.setBlendMode(.clear); body(); c.setBlendMode(.normal) }
        func bar(_ rect: CGRect) {
            let r = min(rect.width, rect.height) / 2
            c.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
            c.fillPath()
        }
        func record() {
            c.fillEllipse(in: circle(9, 9, 8))
            erase {
                // Two arcs of light on the record, and the hole in the middle.
                c.setLineWidth(1.25)
                c.setLineCap(.round)
                for start in [CGFloat.pi * 0.6, CGFloat.pi * 1.6] {
                    c.addArc(center: CGPoint(x: 9, y: 9), radius: 5.25, startAngle: start, endAngle: start + .pi * 0.3, clockwise: false)
                    c.strokePath()
                }
                c.fillEllipse(in: circle(9, 9, 2))
            }
        }

        c.setFillColor(gray: 0, alpha: 1)
        c.setStrokeColor(gray: 0, alpha: 1)
        switch state {
        case .normal:
            record()
        case .paused:
            c.setLineWidth(1.5)
            c.strokeEllipse(in: circle(9, 9, 7.25))
            bar(CGRect(x: 6, y: 5.5, width: 2, height: 7))
            bar(CGRect(x: 10, y: 5.5, width: 2, height: 7))
        case .review:
            record()
            erase { c.fillEllipse(in: circle(14.75, 14.75, 4.5)) }
            c.fillEllipse(in: circle(14.75, 14.75, 3))
        case .needsAction:
            c.fillEllipse(in: circle(9, 9, 8))
            erase {
                bar(CGRect(x: 7.9, y: 7.5, width: 2.2, height: 6.5))
                c.fillEllipse(in: circle(9, 5, 1.3))
            }
        }
    }
}
