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
            case .studioSmall: small
            }
        }
        .frame(width: 512 * k, height: 512 * k)
    }

    // MARK: Icons

    /// The editor's sibling, as brand/editor/icon.svg is built: the sky, the pane with its shadow, gloss and rim,
    /// and the studio's mark in strokes as thick as the editor's brackets.
    @ViewBuilder private var studio: some View {
        sky
        paneShadow
        pane
        halo(256, 256, radius: 86, stroke: 36, spark: 60, moonOffset: 148, moon: 21)
    }

    /// 16–32 px: the same pane, larger in the tile, with a heavier ring and the spark; no moons.
    @ViewBuilder private var small: some View {
        sky
        RoundedRectangle(cornerRadius: 72 * k, style: .continuous)
            .fill(LinearGradient(colors: [Color(hex: 0x16204F), Color(hex: 0x0B1234)], startPoint: .top, endPoint: .bottom))
            .frame(width: 412 * k, height: 412 * k)
            .position(x: 256 * k, y: 256 * k)
        circleStroke(256, 256, 112, .white, width: 60)
        sparkShape(256, 256, 70, Color(hex: 0x38E1FF))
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

    /// The pane's shadow on the sky, as the editor's.
    private var paneShadow: some View {
        RoundedRectangle(cornerRadius: 56 * k, style: .continuous)
            .fill(Color(hex: 0x0A2A6B, opacity: 0.45))
            .frame(width: 368 * k, height: 328 * k)
            .position(x: 256 * k, y: 270 * k)
            .blur(radius: 12 * k)
    }

    /// The studio's mark in brand strokes: the halo ring in white, the cyan spark as its moon, a white mock moon
    /// on either side.
    @ViewBuilder private func halo(_ cx: CGFloat, _ cy: CGFloat, radius: CGFloat, stroke: CGFloat, spark: CGFloat, moonOffset: CGFloat, moon: CGFloat) -> some View {
        circleStroke(cx, cy, radius, .white, width: stroke)
        sparkShape(cx, cy, spark, Color(hex: 0x38E1FF))
        disc(cx - moonOffset, cy, moon, Color.white)
        disc(cx + moonOffset, cy, moon, Color.white)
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
