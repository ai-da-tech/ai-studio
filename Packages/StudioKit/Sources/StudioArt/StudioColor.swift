import AppKit
import SwiftUI

/// Colours of AI Studio's interface beyond the system ones, each with a night and a day value.
/// The interface is monochrome: ink on a neutral surface. Colour is kept for meaning only,
/// like signal lamps on an instrument panel: warm for what waits for the user, green and red for outcomes.
public enum StudioColor {
    /// The mark and anything that moves while an agent works: the orbiting moon, the scan line, the caret.
    public static let ink = dynamic(night: 0xE8E8EA, day: 0x18181B)
    /// What waits for the user: approvals and questions.
    public static let warm = dynamic(night: 0xFFB86B, day: 0xA85A0C)
    public static let success = dynamic(night: 0x8FE3B0, day: 0x1E7A45)
    public static let failure = dynamic(night: 0xFF9D9D, day: 0xB42318)
    /// Tool names, agent handles and other identifiers: ink, a step back from the text.
    public static let identifier = dynamic(night: 0xCFCFD4, day: 0x2E2E33)
    /// Hairlines between rows and around cards.
    public static let hairline = dynamic(night: 0x262629, day: 0xE2E2DF)
    /// The empty track behind progress bars and the scan line.
    public static let track = dynamic(night: 0x1F1F22, day: 0xE6E6E3)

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
