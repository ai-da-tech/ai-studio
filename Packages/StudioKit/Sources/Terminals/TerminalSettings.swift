import AppKit

/// The terminal's own preferences, set in Settings → Editor → Terminal: its font and size.
public enum TerminalSettings {
    /// A font family; empty is the editor's font.
    public static let fontNameKey = "TerminalFontName"
    /// Points; 0 is the editor's size.
    public static let fontSizeKey = "TerminalFontSize"
    /// The editor's font settings, which an empty choice follows.
    static let editorFontKey = "editor.fontName"
    static let editorSizeKey = "editor.fontSize"

    /// The font terminals use now.
    public static var font: NSFont {
        let defaults = UserDefaults.standard
        let own = defaults.string(forKey: fontNameKey) ?? ""
        let family = own.isEmpty ? (defaults.string(forKey: editorFontKey) ?? "") : own
        let stored = defaults.double(forKey: fontSizeKey)
        let editor = defaults.double(forKey: editorSizeKey)
        let size = CGFloat(min(max(stored > 0 ? stored : (editor > 0 ? editor : 12.5), 8), 36))
        if !family.isEmpty, let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) {
            return font
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }
}
