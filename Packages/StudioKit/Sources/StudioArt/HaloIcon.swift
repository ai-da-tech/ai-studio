import SwiftUI

/// AI Studio's app icon, from the ai-da brand book (brand/icon.svg, brand/editor/icon.svg): the brand's sky, a
/// navy pane as the editor has, and on it the studio's mark in the brand's thick round strokes — the halo ring,
/// the cyan spark inside, a moon on either side.
public enum HaloIcon: String, CaseIterable, Identifiable, Sendable {
    case studio
    /// For 16–32 px: the same pane, ring and spark, without the moons that small sizes lose.
    case studioSmall

    public var id: Self { self }

    /// The icon the app ships with.
    public static let standard = HaloIcon.studio
    /// The icon for 16–32 px.
    public static let small = HaloIcon.studioSmall

    public var title: LocalizedStringKey {
        switch self {
        case .studio: "Studio"
        case .studioSmall: "Studio, small"
        }
    }
}

/// An icon as the brand's tile — corner 112 of 512 — filling its frame.
public struct HaloIconView: View {
    public let icon: HaloIcon

    public init(_ icon: HaloIcon) {
        self.icon = icon
    }

    public var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            SkyArtwork(icon: icon, k: side / 512)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: side * 112 / 512, style: .continuous))
                .overlay {
                    // The brand tile's faint white rim.
                    RoundedRectangle(cornerRadius: side * 110.5 / 512, style: .continuous)
                        .inset(by: side * 1.5 / 512)
                        .stroke(Color.white.opacity(0.18), lineWidth: side * 3 / 512)
                }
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

public extension Color {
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
