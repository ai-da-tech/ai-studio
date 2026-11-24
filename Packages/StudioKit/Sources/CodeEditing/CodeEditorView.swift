import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import SwiftUI

/// A file in CodeEdit's source editor: tree-sitter highlighting for the file's language, line numbers, code
/// folding, a minimap, find and replace, bracket pairs — in the JetBrains New UI colours.
public struct CodeEditorView: View {
    @Binding var text: String
    let url: URL
    let isEditable: Bool
    let marks: DebugMarks?
    @State private var state = SourceEditorState()
    @Environment(\.colorScheme) private var colorScheme

    /// `marks` shows breakpoints and where the program stopped, and reports clicks in the gutter.
    public init(text: Binding<String>, url: URL, isEditable: Bool = true, marks: DebugMarks? = nil) {
        _text = text
        self.url = url
        self.isEditable = isEditable
        self.marks = marks
    }

    public var body: some View {
        SourceEditor(
            $text,
            language: EditorLanguages.detect(url: url, text: text),
            configuration: SourceEditorConfiguration(
                appearance: .init(
                    theme: colorScheme == .dark ? JetBrainsTheme.dark : JetBrainsTheme.light,
                    font: .monospacedSystemFont(ofSize: 12.5, weight: .regular),
                    lineHeightMultiple: 1.35,
                    wrapLines: false,
                    tabWidth: 4
                ),
                behavior: .init(isEditable: isEditable, indentOption: .spaces(count: 4)),
                peripherals: .init(showMinimap: true, showReformattingGuide: false, showFoldingRibbon: true)
            ),
            state: $state,
            coordinators: marks.map { [DebugMarksCoordinator(marks: $0)] } ?? []
        )
        // Views stopped clipping their contents by default in macOS 14; the editor's gutter and overscroll
        // would otherwise draw over the views above it. A layer mask keeps everything, minimap included, inside.
        .clipShape(Rectangle())
        // Each file starts at its top with its own cursor.
        .id(url)
    }
}

/// The editor colours of JetBrains New UI: Dark and Light. On the main actor, where the editor is: CodeEdit's
/// theme type isn't `Sendable`.
@MainActor
public enum JetBrainsTheme {
    public static let dark = EditorTheme(
        text: .init(color: rgb(0xBCBEC4)),
        insertionPoint: rgb(0xCED0D6),
        invisibles: .init(color: rgb(0x6F737A)),
        background: rgb(0x1E1F22),
        lineHighlight: rgb(0x26282E),
        selection: rgb(0x214283),
        keywords: .init(color: rgb(0xCF8E6D)),
        commands: .init(color: rgb(0x56A8F5)),
        types: .init(color: rgb(0x6FAFBD)),
        attributes: .init(color: rgb(0xB3AE60)),
        variables: .init(color: rgb(0xC77DBB)),
        values: .init(color: rgb(0xC77DBB)),
        numbers: .init(color: rgb(0x2AACB8)),
        strings: .init(color: rgb(0x6AAB73)),
        characters: .init(color: rgb(0x6AAB73)),
        comments: .init(color: rgb(0x7A7E85), italic: true)
    )

    public static let light = EditorTheme(
        text: .init(color: rgb(0x080808)),
        insertionPoint: rgb(0x000000),
        invisibles: .init(color: rgb(0xADADAD)),
        background: rgb(0xFFFFFF),
        lineHighlight: rgb(0xF5F8FE),
        selection: rgb(0xA6D2FF),
        keywords: .init(color: rgb(0x0033B3)),
        commands: .init(color: rgb(0x00627A)),
        types: .init(color: rgb(0x008080)),
        attributes: .init(color: rgb(0x9E880D)),
        variables: .init(color: rgb(0x871094)),
        values: .init(color: rgb(0x871094)),
        numbers: .init(color: rgb(0x1750EB)),
        strings: .init(color: rgb(0x067D17)),
        characters: .init(color: rgb(0x067D17)),
        comments: .init(color: rgb(0x8C8C8C), italic: true)
    )

    private static func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
