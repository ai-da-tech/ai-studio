import AppKit
import CoreText

/// The editor's look and behaviour, as Settings → Editor sets them; kept in user defaults under these keys,
/// which the editor watches, so a change shows at once.
public enum EditorSettings {
    public enum Key {
        public static let fontName = "editor.fontName"
        public static let fontSize = "editor.fontSize"
        public static let lineHeight = "editor.lineHeight"
        public static let letterSpacing = "editor.letterSpacing"
        public static let tabWidth = "editor.tabWidth"
        public static let indentWithTabs = "editor.indentWithTabs"
        public static let wrapLines = "editor.wrapLines"
        public static let showMinimap = "editor.showMinimap"
        public static let showFolding = "editor.showFolding"
        public static let showInvisibles = "editor.showInvisibles"
        public static let columnGuide = "editor.columnGuide"
        /// Format with the language server's formatter on saving.
        public static let formatOnSave = "editor.formatOnSave"
        public static let bracketEmphasis = "editor.bracketEmphasis"
        /// The files panel on the code's right, as it is by default, or on its left.
        public static let filesOnRight = "editor.filesOnRight"
        /// When changed files save by themselves: `off`, `delay` (after typing stops) or `focus` (on leaving
        /// the window or the app).
        public static let autoSave = "editor.autoSave"
        public static let autoSaveSeconds = "editor.autoSaveSeconds"
    }

    public enum Defaults {
        public static let autoSaveSeconds = 2
        public static let fontSize = 12.5
        public static let lineHeight = 1.35
        public static let letterSpacing = 1.0
        public static let tabWidth = 4
        public static let showMinimap = true
        public static let showFolding = true
        /// 0: no guide.
        public static let columnGuide = 0
        public static let bracketEmphasis = BracketStyle.flash.rawValue
    }

    /// How the bracket matching the one at the cursor is shown.
    public enum BracketStyle: String, CaseIterable, Sendable {
        case flash, bordered, underline, none
    }

    /// Monospaced font families on this Mac, for the picker; the system's own (SF Mono) is the empty name.
    public static var monospacedFamilies: [String] {
        let collection = CTFontCollectionCreateFromAvailableFonts(nil)
        let descriptors = CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] ?? []
        let families = Set(descriptors.compactMap { descriptor -> String? in
            guard let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [String: Any],
                  let value = traits[kCTFontSymbolicTrait as String] as? NSNumber,
                  CTFontSymbolicTraits(rawValue: value.uint32Value).contains(.monoSpaceTrait) else { return nil }
            return CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String
        })
        return families.sorted()
    }

    /// The font: the family picked, at the size picked; the system's monospaced font when none is, or it is gone.
    public static func font(family: String, size: Double) -> NSFont {
        let size = CGFloat(min(max(size, 8), 36))
        if !family.isEmpty, let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) {
            return font
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }
}
