import AppKit
import SwiftUI

/// AI Studio's mark inside the app: the halo of the app icon — a ring in ink, the brand's spark inside
/// and the two mock moons on either side — on the 24-unit grid of the menu bar glyph so the two match.
///
/// While an agent thinks, the right mock moon leaves its place and circles the ring. At rest the mark is still.
/// With Reduce Motion on, thinking shows as that moon resting on top of the ring.
public struct HaloMark: View {
    public var isThinking: Bool
    /// The ring and moons, and the spark: ink and the brand's cyan, or white and navy on the sky.
    public var ink: Color
    public var spark: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(isThinking: Bool = false, ink: Color = StudioColor.ink, spark: Color = StudioColor.spark) {
        self.isThinking = isThinking
        self.ink = ink
        self.spark = spark
    }

    public var body: some View {
        GeometryReader { geometry in
            let u = min(geometry.size.width, geometry.size.height) / 24
            ZStack {
                Circle()
                    .stroke(ink, lineWidth: 2 * u)
                    .frame(width: 17 * u, height: 17 * u)
                Spark()
                    .fill(spark)
                    .frame(width: 9 * u, height: 9 * u)
                moon(u, turn: 0.75)
                if !isThinking {
                    moon(u, turn: 0.25)
                } else if reduceMotion {
                    moon(u, turn: 0)
                } else {
                    // Starts from the right, where the moon rests, and turns with one repeating rotation — not a
                    // view rebuilt each frame, which kept the window (and the glass under it) redrawing.
                    OrbitingMoon(u: u, ink: ink)
                }
            }
            .frame(width: 24 * u, height: 24 * u)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    /// A mock moon at `turn` (0…1, from the top, clockwise) on the ring.
    private func moon(_ u: CGFloat, turn: Double) -> some View {
        let angle = turn * 2 * .pi
        return Circle()
            .fill(ink)
            .frame(width: 3.6 * u, height: 3.6 * u)
            .offset(x: 8.5 * u * sin(angle), y: -8.5 * u * cos(angle))
    }
}

/// The thinking moon: placed at rest on the right, its layer turned by Core Animation once every 2.4 seconds — the
/// render server turns it, so the app doesn't redraw anything per frame (a SwiftUI animation or a TimelineView did,
/// with the glass under it, about a tenth of a core while agents ran).
private struct OrbitingMoon: NSViewRepresentable {
    let u: CGFloat
    let ink: Color

    func makeNSView(context: Context) -> OrbitView { OrbitView() }

    func updateNSView(_ view: OrbitView, context: Context) {
        view.u = u
        view.ink = NSColor(ink)
        view.needsLayout = true
    }

    final class OrbitView: NSView {
        var u: CGFloat = 1
        var ink = NSColor.labelColor
        private let orbit = CALayer()
        private let moon = CALayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(orbit)
            orbit.addSublayer(moon)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            orbit.bounds = bounds
            orbit.position = CGPoint(x: bounds.midX, y: bounds.midY)
            let size = 3.6 * u
            moon.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            moon.cornerRadius = size / 2
            moon.position = CGPoint(x: bounds.midX + 8.5 * u, y: bounds.midY)
            effectiveAppearance.performAsCurrentDrawingAppearance { moon.backgroundColor = ink.cgColor }
            CATransaction.commit()
            if orbit.animation(forKey: "orbit") == nil, window != nil { spin() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { spin() } else { orbit.removeAnimation(forKey: "orbit") }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsLayout = true
        }

        /// Clockwise on screen: AppKit's layers turn counter-clockwise for positive angles.
        private func spin() {
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = -2 * Double.pi
            turn.duration = 2.4
            turn.repeatCount = .infinity
            orbit.add(turn, forKey: "orbit")
        }
    }
}
