import AppKit
import SwiftUI

/// Colours of AI Studio's interface beyond the system ones, each with a night and a day value, after the
/// JetBrains New UI Dark and Light themes, like ai-editor: neutral greys, a blue accent. The brand lives in
/// the icon and the mark's spark. Colour carries meaning: blue for what the user acts on, amber for what
/// waits for them, green and red for outcomes only.
public enum StudioColor {
    /// The mark and text drawn in ink.
    public static let ink = dynamic(night: 0xDFE1E5, day: 0x1E1F22)
    /// Links, selection, the caret.
    public static let accent = dynamic(night: 0x548AF7, day: 0x3574F0)
    /// The spark inside the mark: the brand's sign for AI.
    public static let spark = dynamic(night: 0x38E1FF, day: 0x1FB6FF)
    /// What waits for the user: approvals and questions.
    public static let waiting = dynamic(night: 0xF2C55C, day: 0xA46704)
    public static let success = dynamic(night: 0x5FB865, day: 0x208A3C)
    public static let failure = dynamic(night: 0xF75464, day: 0xDB3B4B)
    /// Tool names, agent handles and other identifiers: ink, a step back from the text.
    public static let identifier = dynamic(night: 0xBCBEC4, day: 0x494B57)
    /// Hairlines between rows and around cards.
    public static let hairline = dynamic(night: 0x393B40, day: 0xEBECF0)
    /// The empty track behind progress bars and the scan line.
    public static let track = dynamic(night: 0x393B40, day: 0xDFE1E5)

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
