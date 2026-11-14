import AppKit
import SwiftUI

/// Colours of Nimb's interface beyond the system ones, each with a night and a day value.
public enum NimbColor {
    /// Glow and progress: the halo's blue haze.
    public static let halo = dynamic(night: 0x8FA8FF, day: 0x4B5FD6)
    /// What waits for the user: approvals and questions. The halo's warm inner edge.
    public static let warm = dynamic(night: 0xFFB08A, day: 0xC85A2C)
    /// Tool names and other identifiers in agent steps.
    public static let identifier = dynamic(night: 0xC9D4FF, day: 0x3446B8)
    public static let success = dynamic(night: 0x9EF0B9, day: 0x1E8A4C)
    public static let failure = dynamic(night: 0xFFB4B4, day: 0xB42318)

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
