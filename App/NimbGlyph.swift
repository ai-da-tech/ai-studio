import AppKit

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
