import SwiftUI

/// AI Studio's mark inside the app: the lunar halo of the app icon reduced to ink — a ring, the moon inside
/// and the two mock moons on either side — on the 24-unit grid of the menu bar glyph so the two match.
///
/// While an agent thinks, the right mock moon leaves its place and circles the ring. At rest the mark is still.
/// With Reduce Motion on, thinking shows as that moon resting on top of the ring.
public struct HaloMark: View {
    public var isThinking: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(isThinking: Bool = false) {
        self.isThinking = isThinking
    }

    public var body: some View {
        GeometryReader { geometry in
            let u = min(geometry.size.width, geometry.size.height) / 24
            ZStack {
                Circle()
                    .stroke(StudioColor.ink, lineWidth: 1.7 * u)
                    .frame(width: 17 * u, height: 17 * u)
                Circle()
                    .fill(StudioColor.ink)
                    .frame(width: 6.4 * u, height: 6.4 * u)
                moon(u, turn: 0.75)
                if !isThinking {
                    moon(u, turn: 0.25)
                } else if reduceMotion {
                    moon(u, turn: 0)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                        // Starts from the right, where the moon rests.
                        moon(u, turn: (0.25 + context.date.timeIntervalSinceReferenceDate / 2.4).truncatingRemainder(dividingBy: 1))
                    }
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
            .fill(StudioColor.ink)
            .frame(width: 3.6 * u, height: 3.6 * u)
            .offset(x: 8.5 * u * sin(angle), y: -8.5 * u * cos(angle))
    }
}
