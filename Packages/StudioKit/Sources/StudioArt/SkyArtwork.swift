import SwiftUI

/// The ai-da family icons (brand/icon.svg, brand/editor/icon.svg): the sky tile with soft colour blooms,
/// clouds, rounded strokes in white and navy, and the four-point spark. Laid out on the brand's 512-unit grid.
struct SkyArtwork: View {
    let icon: HaloIcon
    /// Points per brand unit.
    let k: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch icon {
            case .studio: studio
            case .skyHalo: skyHalo
            case .spark: spark
            default: skyFlat
            }
        }
        .frame(width: 512 * k, height: 512 * k)
    }

    // MARK: Icons

    /// The editor's sibling: a navy pane on the sky holding the halo — a white ring, the cyan spark
    /// as the moon and the two mock moons beside it.
    @ViewBuilder private var studio: some View {
        sky
        RoundedRectangle(cornerRadius: 56 * k, style: .continuous)
            .fill(Color(hex: 0x0A2A6B, opacity: 0.45))
            .frame(width: 368 * k, height: 328 * k)
            .position(x: 256 * k, y: 270 * k)
            .blur(radius: 12 * k)
        pane
        halo(256, 256, radius: 92, ring: .white, spark: Color(hex: 0x38E1FF), sparkScale: 46, moonOffset: 146)
    }

    /// The halo straight on the sky, above the brand's clouds: a white ring, a navy spark inside.
    @ViewBuilder private var skyHalo: some View {
        sky
        clouds
        circleStroke(256, 236, 112, Color(hex: 0x0A2A6B, opacity: 0.35), width: 30)
            .blur(radius: 10 * k)
            .offset(y: 8 * k)
        halo(256, 236, radius: 112, ring: .white, spark: Color(hex: 0x0E1440), sparkScale: 54, moonOffset: 168)
    }

    /// The brand spark on its own: a large white star with the navy dot of «ai» beside it.
    @ViewBuilder private var spark: some View {
        sky
        clouds
        sparkShape(262, 238, 150, Color(hex: 0x0A2A6B, opacity: 0.35))
            .blur(radius: 10 * k)
            .offset(y: 8 * k)
        sparkShape(262, 238, 150, .white)
        sparkShape(150, 124, 40, Color(hex: 0x0E1440))
    }

    /// 16–32 px: the sky as a plain gradient, a thick ring and a spark.
    @ViewBuilder private var skyFlat: some View {
        LinearGradient(colors: [Color(hex: 0x4A6BFF), Color(hex: 0x1FB6FF)], startPoint: .topLeading, endPoint: .bottomTrailing)
        circleStroke(256, 256, 150, .white, width: 56)
        sparkShape(256, 256, 84, Color(hex: 0x0E1440))
    }

    // MARK: Pieces

    /// The brand sky: blue with blurred blooms of indigo, violet, cyan and pink.
    @ViewBuilder private var sky: some View {
        Color(hex: 0x2E8BFF)
        ZStack(alignment: .topLeading) {
            disc(256, 260, 260, Color(hex: 0x1FB6FF))
            disc(60, 40, 200, Color(hex: 0x5B5BFF))
            disc(490, 60, 170, Color(hex: 0xC66BFF, opacity: 0.75))
            disc(470, 300, 160, Color(hex: 0x38E1FF))
            disc(40, 500, 180, Color(hex: 0xFFB3D9, opacity: 0.6))
        }
        .frame(width: 512 * k, height: 512 * k)
        .blur(radius: 55 * k)
    }

    /// Cumulus along the bottom with a shaded base, and wisps in two corners.
    private var clouds: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array([(40, 494, 70), (130, 469, 62), (215, 492, 58), (300, 464, 66), (390, 486, 60), (470, 466, 70)].enumerated()), id: \.offset) { _, c in
                disc(CGFloat(c.0), CGFloat(c.1), CGFloat(c.2), Color(hex: 0x9CC8FF, opacity: 0.9))
            }
            ForEach(Array([(40, 470, 62), (125, 442, 52), (170, 470, 40), (215, 462, 48), (295, 436, 56), (345, 462, 40),
                           (390, 458, 50), (470, 436, 62), (256, 540, 120), (90, 545, 100), (430, 545, 100)].enumerated()), id: \.offset) { _, c in
                disc(CGFloat(c.0), CGFloat(c.1), CGFloat(c.2), Color.white)
            }
            ForEach(Array([(430, 38, 44), (478, 62, 46), (388, 56, 30), (455, 20, 40)].enumerated()), id: \.offset) { _, c in
                disc(CGFloat(c.0), CGFloat(c.1), CGFloat(c.2), Color.white.opacity(0.6))
            }
            ForEach(Array([(14, 150, 38), (-6, 184, 44), (36, 176, 26)].enumerated()), id: \.offset) { _, c in
                disc(CGFloat(c.0), CGFloat(c.1), CGFloat(c.2), Color.white.opacity(0.45))
            }
        }
        .frame(width: 512 * k, height: 512 * k)
        .blur(radius: 7 * k)
    }

    /// The editor's pane: navy, lighter at the top, with a gloss and a faint white edge.
    @ViewBuilder private var pane: some View {
        let shape = RoundedRectangle(cornerRadius: 56 * k, style: .continuous)
        ZStack {
            shape.fill(LinearGradient(colors: [Color(hex: 0x16204F), Color(hex: 0x0B1234)], startPoint: .top, endPoint: .bottom))
            shape.fill(LinearGradient(stops: [.init(color: .white.opacity(0.14), location: 0), .init(color: .white.opacity(0), location: 0.5)], startPoint: .top, endPoint: .bottom))
            shape.inset(by: 1.5 * k).stroke(Color.white.opacity(0.16), lineWidth: 3 * k)
        }
        .frame(width: 368 * k, height: 328 * k)
        .position(x: 256 * k, y: 256 * k)
    }

    /// AI Studio's halo in brand strokes: a ring, the spark for the moon, a mock moon on either side.
    @ViewBuilder private func halo(_ cx: CGFloat, _ cy: CGFloat, radius: CGFloat, ring: Color, spark: Color, sparkScale: CGFloat, moonOffset: CGFloat) -> some View {
        circleStroke(cx, cy, radius, ring, width: 30)
        sparkShape(cx, cy, sparkScale, spark)
        disc(cx - moonOffset, cy, 15, ring)
        disc(cx + moonOffset, cy, 15, ring)
    }

    private func disc(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat, _ style: some ShapeStyle) -> some View {
        Circle()
            .fill(style)
            .frame(width: 2 * radius * k, height: 2 * radius * k)
            .position(x: cx * k, y: cy * k)
    }

    private func circleStroke(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat, _ color: Color, width: CGFloat) -> some View {
        Circle()
            .stroke(color, lineWidth: width * k)
            .frame(width: 2 * radius * k, height: 2 * radius * k)
            .position(x: cx * k, y: cy * k)
    }

    private func sparkShape(_ cx: CGFloat, _ cy: CGFloat, _ scale: CGFloat, _ style: some ShapeStyle) -> some View {
        Spark()
            .fill(style)
            .frame(width: 2 * scale * k, height: 2 * scale * k)
            .position(x: cx * k, y: cy * k)
    }
}

/// The brand's four-point star, the dot over «i» in the ai-da mark.
struct Spark: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: c.x + x * r, y: c.y + y * r) }
        var path = Path()
        path.move(to: p(0, -1))
        path.addCurve(to: p(1, 0), control1: p(0.12, -0.12), control2: p(0.12, -0.12))
        path.addCurve(to: p(0, 1), control1: p(0.12, 0.12), control2: p(0.12, 0.12))
        path.addCurve(to: p(-1, 0), control1: p(-0.12, 0.12), control2: p(-0.12, 0.12))
        path.addCurve(to: p(0, -1), control1: p(-0.12, -0.12), control2: p(-0.12, -0.12))
        path.closeSubpath()
        return path
    }
}
