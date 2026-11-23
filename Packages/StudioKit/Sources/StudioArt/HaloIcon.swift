import SwiftUI

/// AI Studio's app icons. The default is from the ai-da family (brand/icon.svg, brand/editor/icon.svg):
/// the lunar halo on a navy pane over the brand sky. The graphite halos are kept as alternatives.
public enum HaloIcon: String, CaseIterable, Identifiable, Sendable {
    case studio
    case skyHalo
    case spark
    case skyFlat
    case mockMoons
    case flat
    case fullMoon
    case crescent
    case hills
    case crown
    case eclipse

    public var id: Self { self }

    /// The icon the app ships with.
    public static let standard = HaloIcon.studio
    /// The icon for 16–32 px, whose shapes survive small sizes.
    public static let small = HaloIcon.skyFlat

    public var title: LocalizedStringKey {
        switch self {
        case .studio: "Studio"
        case .skyHalo: "Sky Halo"
        case .spark: "Spark"
        case .skyFlat: "Sky Flat"
        case .mockMoons: "Mock Moons"
        case .flat: "Flat"
        case .fullMoon: "Full Moon"
        case .crescent: "Crescent"
        case .hills: "Over the Hills"
        case .crown: "Crown"
        case .eclipse: "Eclipse"
        }
    }
}

/// An icon as a squircle that fills its frame. Artwork is laid out on a 168-unit grid.
public struct HaloIconView: View {
    public let icon: HaloIcon

    public init(_ icon: HaloIcon) {
        self.icon = icon
    }

    public var body: some View {
        GeometryReader { geometry in
            let u = min(geometry.size.width, geometry.size.height) / 168
            Artwork(icon: icon, u: u)
                .frame(width: 168 * u, height: 168 * u)
                .clipShape(RoundedRectangle(cornerRadius: 37.8 * u, style: .continuous))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// The icon on Apple's macOS app icon grid: an 824-point body centred in 1024 with a soft shadow.
public struct AppIconCanvas: View {
    public let icon: HaloIcon

    public init(icon: HaloIcon) {
        self.icon = icon
    }

    public var body: some View {
        GeometryReader { geometry in
            let side = geometry.size.width
            HaloIconView(icon)
                .frame(width: side * 824 / 1024, height: side * 824 / 1024)
                .shadow(color: .black.opacity(0.3), radius: side * 10 / 1024, y: side * 10 / 1024)
                .frame(width: side, height: side)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

private struct Artwork: View {
    let icon: HaloIcon
    let u: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch icon {
            case .studio, .skyHalo, .spark, .skyFlat: SkyArtwork(icon: icon, k: u * 168 / 512)
            case .mockMoons: mockMoons
            case .flat: flat
            case .fullMoon: fullMoon
            case .crescent: crescent
            case .hills: hills
            case .crown: crown
            case .eclipse: eclipse
            }
        }
        .frame(width: 168 * u, height: 168 * u)
    }

    // MARK: Lunar halos

    /// A crisp 22° halo in graphite and white, as AI Studio's monochrome interface: the halo, the moon inside
    /// and the two mock moons beside it, with no colour of their own.
    @ViewBuilder private var mockMoons: some View {
        graphite
        stars([(24, 26, 1, 0.7), (146, 24, 0.9, 0.6), (146, 146, 1, 0.5), (22, 146, 0.8, 0.5)])
        disc(84, 84, 78, neutralHalo(78))
        ring(84, 84, 58, Color.white.opacity(0.16), width: 8).blur(radius: 3 * u)
        ring(84, 84, 54.5, Color.white.opacity(0.88), width: 2.2)
        ring(84, 84, 52.3, Color.white.opacity(0.3), width: 2).blur(radius: 0.6 * u)
        // Mock moons are stretched sideways, brightest where they touch the halo.
        ForEach([29.5, 138.5], id: \.self) { x in
            oval(x, 84, 12, 6, Color.white.opacity(0.4)).blur(radius: 3 * u)
            oval(x, 84, 4, 2, Color.white).blur(radius: 0.7 * u)
        }
        disc(84, 84, 20, Color.white.opacity(0.3)).blur(radius: 6 * u)
        disc(84, 84, 13, neutralMoonGradient(13))
    }

    /// The same halo in flat shapes, for 16–32 px and tinted menus.
    @ViewBuilder private var flat: some View {
        Color(hex: 0x16161A)
        ring(84, 84, 50, Color(hex: 0xE8E8EA), width: 7)
        disc(84, 84, 19, Color(hex: 0xF2F2F2))
        ForEach([34.0, 134.0], id: \.self) { x in
            disc(x, 84, 6, Color(hex: 0x16161A))
            disc(x, 84, 4, Color.white)
        }
    }

    @ViewBuilder private var fullMoon: some View {
        night
        haze(50, 120, 70, 16, 0.06)
        haze(120, 52, 60, 12, 0.05)
        stars([(22, 24, 1, 0.7), (148, 20, 0.9, 0.6), (150, 148, 1, 0.5), (16, 150, 0.8, 0.5)])
        disc(84, 84, 76, halo(76))
        disc(84, 84, 24, Color.white.opacity(0.35)).blur(radius: 6 * u)
        moon(84, 84, 16)
        disc(79, 80, 3.2, Color(hex: 0xB9B4A3, opacity: 0.45))
        disc(89, 88, 2.4, Color(hex: 0xB9B4A3, opacity: 0.4))
        disc(86, 77, 1.6, Color(hex: 0xB9B4A3, opacity: 0.4))
    }

    @ViewBuilder private var crescent: some View {
        night
        haze(60, 126, 70, 14, 0.06)
        stars([(24, 30, 1, 0.7), (146, 26, 0.9, 0.6), (140, 146, 1, 0.5)])
        disc(84, 84, 76, halo(76))
        disc(84, 84, 17, Color(hex: 0xC9D2FF, opacity: 0.12))
        disc(80, 88, 20, Color.white.opacity(0.25)).blur(radius: 6 * u)
        Circle()
            .fill(moonGradient(17))
            .frame(width: 34 * u, height: 34 * u)
            .mask {
                ZStack {
                    Rectangle()
                    Circle()
                        .frame(width: 30 * u, height: 30 * u)
                        .offset(x: 8 * u, y: -6 * u)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .position(x: 84 * u, y: 84 * u)
    }

    @ViewBuilder private var hills: some View {
        LinearGradient(
            stops: [.init(color: Color(hex: 0x070A1F), location: 0), .init(color: Color(hex: 0x22285A), location: 0.7), .init(color: Color(hex: 0x4A3A6A), location: 1)],
            startPoint: .top,
            endPoint: .bottom
        )
        stars([(22, 22, 1, 0.7), (148, 30, 0.9, 0.6), (40, 60, 0.7, 0.5)])
        disc(84, 72, 72, halo(72))
        disc(84, 72, 22, Color.white.opacity(0.35)).blur(radius: 6 * u)
        moon(84, 72, 14)
        Path { path in
            path.move(to: point(0, 132))
            path.addCurve(to: point(74, 126), control1: point(30, 112), control2: point(52, 118))
            path.addCurve(to: point(168, 120), control1: point(98, 134), control2: point(122, 108))
            path.addLine(to: point(168, 168))
            path.addLine(to: point(0, 168))
            path.closeSubpath()
        }
        .fill(Color(hex: 0x05060E))
        Path { path in
            path.move(to: point(0, 146))
            path.addCurve(to: point(120, 140), control1: point(40, 134), control2: point(80, 150))
            path.addCurve(to: point(168, 142), control1: point(140, 136), control2: point(156, 138))
            path.addLine(to: point(168, 168))
            path.addLine(to: point(0, 168))
            path.closeSubpath()
        }
        .fill(Color(hex: 0x020208))
    }

    // MARK: First series

    /// A sphere wrapped by a tilted halo that passes behind it.
    @ViewBuilder private var crown: some View {
        LinearGradient(colors: [Color(hex: 0x272C68), Color(hex: 0x0B0C1C)], startPoint: .topLeading, endPoint: UnitPoint(x: 0.6, y: 1))
        stars([(28, 34, 1, 0.6), (144, 30, 1.2, 0.5), (142, 140, 1, 0.5), (24, 138, 0.8, 0.5)])
        ZStack(alignment: .topLeading) {
            arc(84, 62, 54, 15, from: 0.5, to: 1, Color(hex: 0xDDE2FF, opacity: 0.55), width: 4)
            disc(84, 100, 44, Color(hex: 0x7C8CFF, opacity: 0.45)).blur(radius: 6 * u)
            Circle()
                .fill(RadialGradient(
                    stops: [.init(color: .white, location: 0), .init(color: Color(hex: 0xAEB8FF), location: 0.25), .init(color: Color(hex: 0x7C6CF0), location: 0.6), .init(color: Color(hex: 0x241A5C), location: 1)],
                    center: UnitPoint(x: 0.36, y: 0.32),
                    startRadius: 0,
                    endRadius: 58.5 * u
                ))
                .frame(width: 78 * u, height: 78 * u)
                .position(x: 84 * u, y: 100 * u)
            arc(84, 62, 54, 15, from: 0, to: 0.5, Color(hex: 0xAEB8FF, opacity: 0.7), width: 9).blur(radius: 3 * u)
            arc(84, 62, 54, 15, from: 0, to: 0.5, Color.white, width: 4.5)
        }
        .frame(width: 168 * u, height: 168 * u)
        .rotationEffect(.degrees(-12), anchor: UnitPoint(x: 0.5, y: 92.0 / 168))
    }

    /// A dark disc with a glowing corona and a diamond-ring bead.
    @ViewBuilder private var eclipse: some View {
        LinearGradient(colors: [Color(hex: 0x14151C), .black], startPoint: .topLeading, endPoint: UnitPoint(x: 0.6, y: 1))
        stars([(30, 30, 1, 0.6), (140, 140, 1.2, 0.5), (26, 134, 0.8, 0.5)])
        ring(84, 84, 47, Color(hex: 0x8C9BFF, opacity: 0.75), width: 16).blur(radius: 6 * u)
        ring(84, 84, 44, Color(hex: 0xF1F3FF), width: 2.5)
        disc(84, 84, 43, RadialGradient(
            stops: [.init(color: Color(hex: 0x05060C), location: 0.8), .init(color: Color(hex: 0x161A33), location: 1)],
            center: .center,
            startRadius: 0,
            endRadius: 43 * u
        ))
        disc(115, 53, 12, Color.white.opacity(0.8)).blur(radius: 3 * u)
        disc(115, 53, 4, Color.white)
    }

    // MARK: Pieces

    /// The default icon's sky: graphite, lighter at the top, like the interface's dark surface.
    private var graphite: some View {
        LinearGradient(colors: [Color(hex: 0x1E1E22), Color(hex: 0x08080A)], startPoint: .top, endPoint: .bottom)
    }

    private var night: some View {
        LinearGradient(colors: [Color(hex: 0x070A1F), Color(hex: 0x1A2352)], startPoint: .top, endPoint: .bottom)
    }

    /// A 22° halo: darker sky inside, a sharp reddish inner edge, white, then a fading blue haze.
    private func halo(_ radius: CGFloat) -> RadialGradient {
        RadialGradient(
            stops: [
                .init(color: .black.opacity(0.18), location: 0),
                .init(color: .black.opacity(0.18), location: 0.6),
                .init(color: Color(hex: 0xFFB08A, opacity: 0.55), location: 0.655),
                .init(color: .white.opacity(0.85), location: 0.7),
                .init(color: Color(hex: 0x9FB4FF, opacity: 0.38), location: 0.78),
                .init(color: Color(hex: 0x9FB4FF, opacity: 0), location: 1)
            ],
            center: .center,
            startRadius: 0,
            endRadius: radius * u
        )
    }

    /// The 22° halo without colour: darker sky inside, a sharp white edge, a fading white haze.
    private func neutralHalo(_ radius: CGFloat) -> RadialGradient {
        RadialGradient(
            stops: [
                .init(color: .black.opacity(0.2), location: 0),
                .init(color: .black.opacity(0.2), location: 0.6),
                .init(color: .white.opacity(0.35), location: 0.655),
                .init(color: .white.opacity(0.85), location: 0.7),
                .init(color: .white.opacity(0.16), location: 0.78),
                .init(color: .white.opacity(0), location: 1)
            ],
            center: .center,
            startRadius: 0,
            endRadius: radius * u
        )
    }

    private func neutralMoonGradient(_ radius: CGFloat) -> RadialGradient {
        RadialGradient(
            stops: [.init(color: .white, location: 0), .init(color: Color(hex: 0xEDEDEE), location: 0.6), .init(color: Color(hex: 0xBDBDC1), location: 1)],
            center: UnitPoint(x: 0.42, y: 0.4),
            startRadius: 0,
            endRadius: 1.2 * radius * u
        )
    }

    private func moonGradient(_ radius: CGFloat) -> RadialGradient {
        RadialGradient(
            stops: [.init(color: .white, location: 0), .init(color: Color(hex: 0xF3F1E8), location: 0.6), .init(color: Color(hex: 0xC9C5B6), location: 1)],
            center: UnitPoint(x: 0.42, y: 0.4),
            startRadius: 0,
            endRadius: 1.2 * radius * u
        )
    }

    private func moon(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat) -> some View {
        disc(cx, cy, radius, moonGradient(radius))
    }

    private func disc(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat, _ style: some ShapeStyle) -> some View {
        Circle()
            .fill(style)
            .frame(width: 2 * radius * u, height: 2 * radius * u)
            .position(x: cx * u, y: cy * u)
    }

    private func oval(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ style: some ShapeStyle) -> some View {
        Ellipse()
            .fill(style)
            .frame(width: 2 * rx * u, height: 2 * ry * u)
            .position(x: cx * u, y: cy * u)
    }

    private func ring(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat, _ color: Color, width: CGFloat) -> some View {
        Circle()
            .stroke(color, lineWidth: width * u)
            .frame(width: 2 * radius * u, height: 2 * radius * u)
            .position(x: cx * u, y: cy * u)
    }

    /// Part of an ellipse's outline; trim 0…0.5 is the lower (front) half, 0.5…1 the upper (back) half.
    private func arc(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, from: CGFloat, to: CGFloat, _ color: Color, width: CGFloat) -> some View {
        Ellipse()
            .trim(from: from, to: to)
            .stroke(color, style: StrokeStyle(lineWidth: width * u, lineCap: .round))
            .frame(width: 2 * rx * u, height: 2 * ry * u)
            .position(x: cx * u, y: cy * u)
    }

    /// A faint veil of cirrostratus, the cloud a halo forms in.
    private func haze(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ opacity: Double) -> some View {
        Ellipse()
            .fill(Color.white.opacity(opacity))
            .frame(width: 2 * rx * u, height: 2 * ry * u)
            .position(x: cx * u, y: cy * u)
            .blur(radius: 6 * u)
    }

    private func stars(_ list: [(x: CGFloat, y: CGFloat, r: CGFloat, opacity: Double)]) -> some View {
        ForEach(Array(list.enumerated()), id: \.offset) { _, star in
            disc(star.x, star.y, max(star.r, 0.6), Color.white.opacity(star.opacity))
        }
    }

    private func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: x * u, y: y * u)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}
