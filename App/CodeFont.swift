import AppKit
import CodeEditing
import SwiftUI

/// The editor's font — Settings → Editor's family and size — for code wherever it shows outside the editor:
/// documents, queries, keys, values, logs. One size for code across the app, the editor's (the user, 2026-12-11).
enum CodeFont {
    /// The editor's size, `delta` points off it for a smaller line beside code (a caption under a document).
    static func ns(_ delta: Double = 0, weight: NSFont.Weight = .regular) -> NSFont {
        let defaults = UserDefaults.standard
        let size = (defaults.object(forKey: EditorSettings.Key.fontSize) as? Double ?? EditorSettings.Defaults.fontSize) + delta
        let family = defaults.string(forKey: EditorSettings.Key.fontName) ?? ""
        let font = EditorSettings.font(family: family, size: size)
        guard weight != .regular else { return font }
        if family.isEmpty { return .monospacedSystemFont(ofSize: font.pointSize, weight: weight) }
        return NSFontManager.shared.convert(font, toHaveTrait: weight >= .semibold ? .boldFontMask : [])
    }
}

extension Font {
    /// See `CodeFont`.
    static func code(_ delta: Double = 0, weight: Font.Weight = .regular) -> Font {
        let font = Font(CodeFont.ns(delta))
        return weight == .regular ? font : font.weight(weight)
    }
}
