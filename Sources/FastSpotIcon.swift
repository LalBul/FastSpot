import AppKit
import SwiftUI

/// Vector brand mark for FastSpot (lightning bolt + concentric acoustic waves).
/// Shared between the menu bar template icon and SwiftUI views.
enum FastSpotIcon {
    /// Draws the WaveBolt mark optically centered inside `rect` (bottom-up CG coordinates).
    static func drawMark(in rect: CGRect, active: Bool, color: NSColor, context ctx: CGContext) {
        let s = min(rect.width, rect.height)
        // Small -0.017 optical X shift balances the bolt on the left with the two arcs on the right
        let ox = rect.minX + (rect.width - s) / 2.0 - s * 0.017
        let oy = rect.minY + (rect.height - s) / 2.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }

        ctx.saveGState()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // 1. Sleek SF-Symbol-inspired lightning bolt with subtly rounded corners
        let boltPts: [CGPoint] = [
            pt(0.455, 0.875), // top apex
            pt(0.115, 0.485), // mid-left outer
            pt(0.325, 0.485), // mid-left inner
            pt(0.225, 0.125), // bottom apex
            pt(0.565, 0.515), // mid-right outer
            pt(0.355, 0.515), // mid-right inner
        ]
        let radii: [CGFloat] = [
            s * 0.032,
            s * 0.036,
            s * 0.015,
            s * 0.032,
            s * 0.036,
            s * 0.015,
        ]

        let boltPath = CGMutablePath()
        let count = boltPts.count
        for i in 0..<count {
            let prev = boltPts[(i - 1 + count) % count]
            let curr = boltPts[i]
            let next = boltPts[(i + 1) % count]
            if i == 0 {
                let mid = CGPoint(x: (prev.x + curr.x) / 2.0, y: (prev.y + curr.y) / 2.0)
                boltPath.move(to: mid)
            }
            boltPath.addArc(tangent1End: curr, tangent2End: next, radius: radii[i])
        }
        boltPath.closeSubpath()

        ctx.setFillColor(color.cgColor)
        ctx.addPath(boltPath)
        ctx.fillPath()

        // 2. Two concentric acoustic sound waves radiating to the right
        let arcCenter = pt(0.40, 0.50)
        let lineWidth = max(1.35, s * 0.088)
        ctx.setLineCap(.round)
        ctx.setLineWidth(lineWidth)

        let innerAlpha: CGFloat = active ? 1.0 : 0.92
        ctx.setStrokeColor(color.withAlphaComponent(innerAlpha).cgColor)
        ctx.beginPath()
        ctx.addArc(
            center: arcCenter,
            radius: s * 0.305,
            startAngle: -36.0 * .pi / 180.0,
            endAngle: 36.0 * .pi / 180.0,
            clockwise: false
        )
        ctx.strokePath()

        let outerAlpha: CGFloat = active ? 1.0 : 0.48
        ctx.setStrokeColor(color.withAlphaComponent(outerAlpha).cgColor)
        ctx.beginPath()
        ctx.addArc(
            center: arcCenter,
            radius: s * 0.475,
            startAngle: -41.0 * .pi / 180.0,
            endAngle: 41.0 * .pi / 180.0,
            clockwise: false
        )
        ctx.strokePath()

        ctx.restoreGState()
    }

    /// Vector template image for NSStatusBarButton (adapts automatically to light/dark menu bars & Retina scales).
    static func menuBarImage(playing: Bool) -> NSImage {
        let size = NSSize(width: 19, height: 18)
        let image = NSImage(size: size, flipped: false) { dstRect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let drawRect = dstRect.insetBy(dx: 0.5, dy: 0.0)
            drawMark(in: drawRect, active: playing, color: .black, context: ctx)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "FastSpot"
        return image
    }

    /// Crisp white WaveBolt rendered at the requested size for SwiftUI badges.
    static func badgeGlyphImage(size: CGFloat, active: Bool = true) -> NSImage {
        let imgSize = NSSize(width: size, height: size)
        let image = NSImage(size: imgSize, flipped: false) { dstRect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            drawMark(in: dstRect, active: active, color: .white, context: ctx)
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// Emerald rounded-square FastSpot emblem used in the popover header.
struct FastSpotBadgeView: View {
    var active: Bool = true

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.84, blue: 0.45),
                            Color(red: 0.04, green: 0.48, blue: 0.25)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            Image(nsImage: FastSpotIcon.badgeGlyphImage(size: 18, active: active))
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
        }
        .frame(width: 28, height: 28)
        .shadow(color: Color.black.opacity(0.18), radius: 2, y: 1)
    }
}
