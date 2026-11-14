import AppKit
import SwiftUI

/// Nimb's mark: a glowing sphere under a tilted halo.
struct Orb: View {
    var size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [.white, Color(red: 0.68, green: 0.72, blue: 1), Color(red: 0.49, green: 0.42, blue: 0.94), Color(red: 0.14, green: 0.10, blue: 0.36)],
                        center: UnitPoint(x: 0.36, y: 0.32),
                        startRadius: 0,
                        endRadius: size * 0.75
                    )
                )
                .shadow(color: Color(red: 0.49, green: 0.55, blue: 1).opacity(0.6), radius: size * 0.22)
            Ellipse()
                .trim(from: 0, to: 0.5)
                .stroke(.white, style: StrokeStyle(lineWidth: max(1.5, size * 0.06), lineCap: .round))
                .frame(width: size * 1.3, height: size * 0.36)
                .offset(y: -size * 0.46)
                .rotationEffect(.degrees(-12))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The template image for the menu bar: the app icon's lunar halo — a ring with the moon inside.
@MainActor
enum NimbGlyph {
    static let menuBar: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            let scale = NSAffineTransform()
            scale.scale(by: rect.width / 24)
            scale.concat()
            NSColor.black.set()
            let halo = NSBezierPath(ovalIn: NSRect(x: 3.5, y: 3.5, width: 17, height: 17))
            halo.lineWidth = 1.7
            halo.stroke()
            NSBezierPath(ovalIn: NSRect(x: 8.8, y: 8.8, width: 6.4, height: 6.4)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
