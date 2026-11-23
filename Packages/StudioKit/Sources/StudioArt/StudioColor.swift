import AppKit
import SwiftUI

/// Colours of AI Studio's interface beyond the system ones, each with a night and a day value, taken from
/// the ai-da mark (brand/icon.svg): navy panes and cyan by night, calm neutral surfaces and blue by day.
/// Colour carries meaning: the accent for what the user acts on, violet for what waits for them,
/// green and red for outcomes only.
public enum StudioColor {
    /// The mark and text drawn in brand ink: white on navy by night, navy on white by day.
    public static let ink = dynamic(night: 0xEEF2FF, day: 0x141833)
    /// Links, selection, the caret and the spark beside an agent's answer.
    public static let accent = dynamic(night: 0x38E1FF, day: 0x1A62DB)
    /// The spark: the brand's sign for AI.
    public static let spark = dynamic(night: 0x38E1FF, day: 0x1FB6FF)
    /// What waits for the user: approvals and questions. The violet of the brand sky.
    public static let waiting = dynamic(night: 0xD9A6FF, day: 0x7A2CC0)
    public static let success = dynamic(night: 0x9BEBC0, day: 0x14663A)
    public static let failure = dynamic(night: 0xFFB0BC, day: 0xA3122E)
    /// Tool names, agent handles and other identifiers: ink, a step back from the text.
    public static let identifier = dynamic(night: 0xC9D2F0, day: 0x2A3256)
    /// Hairlines between rows and around cards.
    public static let hairline = dynamic(night: 0x26305E, day: 0xE3E8F1)
    /// The empty track behind progress bars and the scan line.
    public static let track = dynamic(night: 0x1C2654, day: 0xE6EAF2)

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
