import AppKit

/// The template image for the menu bar: the app icon's halo — a ring, the spark inside and a mock moon on either side.
/// Same shapes as `HaloMark`.
@MainActor
enum StudioGlyph {
    static let menuBar: NSImage = image()

    /// The glyph with its spark grown or shrunk and its ring faded — a frame of the pulse while agents work — and,
    /// with `badge`, a dot at the top right for tasks waiting for the user.
    static func image(spark size: Double = 1, ring: Double = 1, badge: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            let scale = NSAffineTransform()
            scale.scale(by: rect.width / 24)
            scale.concat()
            NSColor.black.withAlphaComponent(ring).set()
            let halo = NSBezierPath(ovalIn: NSRect(x: 3.5, y: 3.5, width: 17, height: 17))
            halo.lineWidth = 2
            halo.stroke()
            NSColor.black.set()
            // The spark: four points joined by curves pulled close to the centre, as in brand/icon.svg.
            let spark = NSBezierPath()
            let (c, r, k) = (12.0, 4.5 * size, 0.54 * size)
            spark.move(to: NSPoint(x: c, y: c - r))
            spark.curve(to: NSPoint(x: c + r, y: c), controlPoint1: NSPoint(x: c + k, y: c - k), controlPoint2: NSPoint(x: c + k, y: c - k))
            spark.curve(to: NSPoint(x: c, y: c + r), controlPoint1: NSPoint(x: c + k, y: c + k), controlPoint2: NSPoint(x: c + k, y: c + k))
            spark.curve(to: NSPoint(x: c - r, y: c), controlPoint1: NSPoint(x: c - k, y: c + k), controlPoint2: NSPoint(x: c - k, y: c + k))
            spark.curve(to: NSPoint(x: c, y: c - r), controlPoint1: NSPoint(x: c - k, y: c - k), controlPoint2: NSPoint(x: c - k, y: c - k))
            spark.fill()
            for x in [3.5, 20.5] {
                NSBezierPath(ovalIn: NSRect(x: x - 1.8, y: 10.2, width: 3.6, height: 3.6)).fill()
            }
            if badge {
                // Cut out around the dot, so it reads apart from the ring.
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: 15, y: 0, width: 9, height: 9)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSBezierPath(ovalIn: NSRect(x: 16.5, y: 1.5, width: 6, height: 6)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
