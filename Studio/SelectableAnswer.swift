import AppKit
import SwiftUI

/// One first responder per message, including while more paragraphs arrive.
struct SelectableAnswer: NSViewRepresentable {
    let text: AttributedString
    var streaming = false
    var completed: ArraySlice<AnswerText.Block> = []
    @Environment(\.openURL) private var openURL
    @Environment(\.selectTaskConversation) private var selectConversation

    final class View: NSTextView {
        var source: AttributedString?
        var completed: ArraySlice<AnswerText.Block> = []
        var prefixLength = 0
        var measured: CGSize?
        var follow: ((URL) -> Void)?
        var selectConversation: (() -> Void)?

        override func selectAll(_ sender: Any?) {
            // First select the answer. Repeating the command extends it to the whole task.
            if let selectConversation, !string.isEmpty,
               selectedRange() == NSRange(location: 0, length: (string as NSString).length) {
                selectConversation()
                return
            }
            super.selectAll(sender)
        }
        var streaming = false

        override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard type == .string else { return super.writeSelection(to: pasteboard, type: type) }
            let range = selectedRange()
            guard range.length > 0, range.location != NSNotFound else { return false }
            return pasteboard.setString((string as NSString).substring(with: range), forType: .string)
        }

        override func clicked(onLink link: Any, at charIndex: Int) {
            if let url = link as? URL { follow?(url) }
            else if let value = link as? String, let url = URL(string: value) { follow?(url) }
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            // Draw the streaming indicator outside the text storage so copying never includes it.
            guard streaming, dirtyRect.maxY >= bounds.maxY - 64,
                  let manager = layoutManager, manager.numberOfGlyphs > 0,
                  let container = textContainer else { return }
            let last = manager.boundingRect(forGlyphRange: NSRange(location: manager.numberOfGlyphs - 1, length: 1), in: container)
            guard !last.isNull, last.maxX.isFinite, last.minY.isFinite else { return }
            NSColor.controlAccentColor.setFill()
            NSRect(x: min(bounds.width - 3, last.maxX + 1), y: last.minY, width: 3, height: last.height).fill()
        }
    }

    func makeNSView(context: Context) -> View {
        Self.makeTextView()
    }

    static func makeTextView() -> View {
        let view = View(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        view.follow = { [openURL] url in openURL(url) }
        view.selectConversation = selectConversation.map { binding in { binding.wrappedValue = true } }
        updateText(in: view)
    }

    func updateText(in view: View) {
        if view.streaming != streaming {
            view.streaming = streaming
            view.needsDisplay = true
        }
        guard let storage = view.textStorage else { return }
        // Completed blocks keep their identity until the stream is rewritten. Keep them
        // in the same text storage so a selection can cross any number of blocks.
        let extends = completed.count >= view.completed.count &&
            zip(view.completed, completed).allSatisfy { $0 === $1 }
        guard !extends || completed.count != view.completed.count || view.source != text else { return }
        let selection = view.selectedRange()
        let start = extends ? view.prefixLength : 0
        let next = NSMutableAttributedString(string: "")
        let fonts = AnswerFonts()
        for block in completed.dropFirst(extends ? view.completed.count : 0) {
            next.append(Self.render(block.text + AttributedString("\n"), fonts: fonts))
        }
        view.prefixLength = start + next.length
        view.completed = completed
        next.append(Self.render(text, fonts: fonts))
        let tail = NSRange(location: start, length: storage.length - start)
        let old = storage.attributedSubstring(from: tail)
        let shared = (old.string as NSString).commonPrefix(with: next.string, options: .literal).utf16.count
        if shared == old.length && old.isEqual(to: next.attributedSubstring(from: NSRange(location: 0, length: shared))) {
            if next.length > shared {
                storage.append(next.attributedSubstring(from: NSRange(location: shared, length: next.length - shared)))
            }
        } else {
            storage.replaceCharacters(in: tail, with: next)
        }
        view.source = text
        view.measured = nil
        if selection.location != NSNotFound, NSMaxRange(selection) <= start + shared, view.selectedRange() != selection {
            view.setSelectedRange(selection)
        }
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: View, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let container = view.textContainer, let manager = view.layoutManager else { return nil }
        if let size = view.measured, size.width == width, container.containerSize.width == width { return size }
        if container.containerSize.width != width {
            container.containerSize = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        manager.ensureLayout(for: container)
        let size = CGSize(width: width, height: ceil(manager.usedRect(for: container).maxY))
        view.measured = size
        return size
    }

    // Resolve the common fonts once per update, including when catching up
    // on many Markdown runs after a scroll gesture.
    private struct AnswerFonts {
        let body = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let code = CodeFont.ns()
        let bold: NSFont
        let codeStyle: Font

        init() {
            bold = NSFontManager.shared.convert(body, toHaveTrait: .boldFontMask)
            codeStyle = Font(code)
        }
    }

    private static func render(_ text: AttributedString, fonts: AnswerFonts) -> NSAttributedString {
        let output = NSMutableAttributedString(string: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            let style = run.swiftUI.font
            let code = intent.contains(.code) || style == fonts.codeStyle
            var font = code ? fonts.code : fonts.body
            if style == Font.system(size: 5) { font = .systemFont(ofSize: 5) }
            if style == Font.body.bold() || intent.contains(.stronglyEmphasized) {
                font = font === fonts.body ? fonts.bold : NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .paragraphStyle: paragraph,
                .foregroundColor: run.swiftUI.foregroundColor == Color.secondary ? NSColor.secondaryLabelColor : NSColor.labelColor,
            ]
            if let url = run.link { attributes[.link] = url }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            output.append(NSAttributedString(string: String(text[run.range].characters), attributes: attributes))
        }
        return output
    }
}
