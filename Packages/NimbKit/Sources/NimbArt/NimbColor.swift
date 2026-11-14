import AppKit
import SwiftUI

/// Colours of Nimb's interface beyond the system ones, each with a night and a day value.
/// The interface is neutral; violet is its one accent.
public enum NimbColor {
    /// The accent: progress, the thinking moon, the caret.
    public static let accent = dynamic(night: 0x9B87FF, day: 0x6B55E8)
    /// What waits for the user: approvals and questions.
    public static let warm = dynamic(night: 0xFFB86B, day: 0xA85A0C)
    /// Tool names, agent handles and other identifiers.
    public static let identifier = dynamic(night: 0xB7A9FF, day: 0x5B45D6)
    public static let success = dynamic(night: 0x8FE3B0, day: 0x1E7A45)
    public static let failure = dynamic(night: 0xFF9D9D, day: 0xB42318)
    /// Hairlines between rows and around cards.
    public static let hairline = dynamic(night: 0x26252F, day: 0xE1E0E6)
    /// The mark and other ink drawn in the text colour but without its pure black or white.
    public static let ink = dynamic(night: 0xE6E4EE, day: 0x16151C)
    /// The empty track behind progress bars.
    public static let track = dynamic(night: 0x1F1E27, day: 0xE6E5EB)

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
