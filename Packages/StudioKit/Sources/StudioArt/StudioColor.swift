import AppKit
import SwiftUI

/// Colours of AI Studio's interface beyond the system ones, each with a night and a day value — design v3:
/// by night JetBrains New UI Dark's neutral greys, like ai-editor; by day the "calm" one after the ai-da mark
/// (neutral Mac surfaces, navy text). Colour carries meaning: blue for what the user acts on, the sky's
/// violet for what waits for them, green and red for outcomes only; the spark is the sign of AI.
public enum StudioColor {
    /// Text and the mark: navy by day instead of black, JetBrains' light grey by night.
    public static let ink = dynamic(night: 0xDFE1E5, day: 0x0E1440)
    /// Links, selection, the caret, the main buttons.
    public static let accent = dynamic(night: 0x548AF7, day: 0x1A62DB)
    /// The spark inside the mark: the brand's sign for AI, by an agent's answer and while it thinks.
    public static let spark = dynamic(night: 0x38E1FF, day: 0x1FB6FF)
    /// What waits for the user: approvals and questions — the sky's violet.
    public static let waiting = dynamic(night: 0xC66BFF, day: 0x7A2CC0)
    public static let success = dynamic(night: 0x5FB865, day: 0x1E9A5A)
    public static let failure = dynamic(night: 0xF75464, day: 0xC8263F)
    /// Tool names, agent handles and other identifiers: ink, a step back from the text.
    public static let identifier = dynamic(night: 0xBCBEC4, day: 0x4A5578)
    /// Hairlines between rows and around cards.
    public static let hairline = dynamic(night: 0x393B40, day: 0xE3E8F1)
    /// The empty track behind progress bars and the scan line.
    public static let track = dynamic(night: 0x393B40, day: 0xDFE5F0)
    /// The ground behind the window's content: JetBrains' editor grey by night, a cool white by day.
    public static let ground = dynamic(night: 0x1E1F22, day: 0xF7F9FD)
    /// Raised panes on the ground: cards, the composer, the side panel.
    public static let pane = dynamic(night: 0x2B2D30, day: 0xFFFFFF)

    private static func dynamic(night: UInt32, day: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(rgb: dark ? night : day)
        })
    }
}

private extension NSColor {
    convenience init(rgb: UInt32) {
        self.init(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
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
