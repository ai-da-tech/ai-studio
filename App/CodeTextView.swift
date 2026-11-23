import AppKit
import CodeHighlighting
import SwiftUI

/// Code, read-only, in an `NSTextView`: quick on large files, with line numbers, ⌘F search, no wrapping and
/// tree-sitter highlighting in the JetBrains editor colours.
struct CodeTextView: NSViewRepresentable {
    typealias NSViewType = CodeContainer
    let text: String
    let language: SyntaxLanguage?

    func makeNSView(context: Context) -> CodeContainer {
        CodeContainer()
    }

    /// Exactly the space offered: left to itself, the scroll view asks for its document's full size and
    /// spills over the views around it.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CodeContainer, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 300))
    }

    func updateNSView(_ container: CodeContainer, context: Context) {
        guard context.coordinator.shown != text || context.coordinator.language != language else { return }
        context.coordinator.shown = text
        context.coordinator.language = language
        let textView = container.textView
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: CodeTheme.font,
            .foregroundColor: CodeTheme.text,
        ]))
        container.gutter.textDidChange()
        textView.scroll(.zero)
        context.coordinator.highlight(textView, text: text, language: language)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var shown: String?
        var language: SyntaxLanguage?
        private var highlighting: Task<Void, Never>?

        /// Colours the text once tree-sitter has parsed it, off the main thread.
        func highlight(_ textView: NSTextView, text: String, language: SyntaxLanguage?) {
            highlighting?.cancel()
            // Very large files stay plain: parsing them would take longer than reading them.
            guard let language, text.utf16.count < 2_000_000 else { return }
            highlighting = Task { [weak textView] in
                guard let spans = try? await SyntaxHighlighter.shared.spans(in: text, language: language), !Task.isCancelled,
                      let textView, let storage = textView.textStorage, storage.string == text
                else { return }
                storage.beginEditing()
                for span in spans where NSMaxRange(span.range) <= storage.length {
                    storage.addAttributes(CodeTheme.attributes(for: span.token), range: span.range)
                }
                storage.endEditing()
            }
        }
    }
}

/// The gutter with line numbers and, beside it, Apple's ready-made text view (TextKit 2) in its scroll view:
/// read-only, no wrapping. The numbers are a view of their own rather than an `NSRulerView`, which stops a
/// TextKit 2 text view from drawing its text.
final class CodeContainer: NSView {
    let scrollView = NSTextView.scrollableTextView()
    let gutter = LineNumberGutter()
    var textView: NSTextView { scrollView.documentView as! NSTextView }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = CodeTheme.background
        let textView = textView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.backgroundColor = CodeTheme.background
        textView.textContainerInset = NSSize(width: 4, height: 8)
        textView.selectedTextAttributes = [.backgroundColor: CodeTheme.selection]
        // No wrapping: the text runs as wide as its longest line.
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        gutter.textView = textView
        addSubview(gutter)
        addSubview(scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layout() {
        super.layout()
        gutter.frame = NSRect(x: 0, y: 0, width: gutter.width, height: bounds.height)
        scrollView.frame = NSRect(x: gutter.width, y: 0, width: max(bounds.width - gutter.width, 0), height: bounds.height)
    }

    @objc private func scrolled() {
        gutter.needsDisplay = true
    }
}

/// Line numbers for the visible lines of the text view beside it. Each layout fragment is one line,
/// since the code doesn't wrap.
final class LineNumberGutter: NSView {
    weak var textView: NSTextView?
    private(set) var width: CGFloat = 44
    /// Where each line starts, in UTF-16 offsets.
    private var lineStarts: [Int] = [0]

    override var isFlipped: Bool { true }

    func textDidChange() {
        guard let textView else { return }
        var starts = [0]
        for (offset, unit) in textView.string.utf16.enumerated() where unit == 10 {
            starts.append(offset + 1)
        }
        lineStarts = starts
        width = CGFloat(max(3, String(starts.count).count)) * 8 + 18
        superview?.needsLayout = true
        needsDisplay = true
        // TextKit 2 lays the text out lazily; draw again once it has.
        DispatchQueue.main.async { [weak self] in self?.needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        CodeTheme.background.setFill()
        dirtyRect.fill()
        guard let textView,
              let layoutManager = textView.textLayoutManager,
              let content = layoutManager.textContentManager
        else { return }
        let visible = textView.visibleRect
        let attributes: [NSAttributedString.Key: Any] = [.font: CodeTheme.gutterFont, .foregroundColor: CodeTheme.gutter]
        let start = layoutManager.textViewportLayoutController.viewportRange?.location ?? content.documentRange.location
        layoutManager.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.minY > visible.maxY { return false }
            guard frame.maxY >= visible.minY else { return true }
            let offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            let lineHeight = fragment.textLineFragments.first?.typographicBounds.height ?? frame.height
            let label = "\(lineIndex(containing: offset) + 1)" as NSString
            let size = label.size(withAttributes: attributes)
            let y = frame.minY + textView.textContainerOrigin.y - visible.minY + (lineHeight - size.height) / 2
            label.draw(at: NSPoint(x: width - size.width - 8, y: y), withAttributes: attributes)
            return true
        }
    }

    /// The index of the line containing `offset`.
    private func lineIndex(containing offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }
}

/// The JetBrains New UI editor colours: Dark by night, Light by day.
@MainActor
enum CodeTheme {
    static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let gutterFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let background = dynamic(night: 0x1E1F22, day: 0xFFFFFF)
    static let text = dynamic(night: 0xBCBEC4, day: 0x080808)
    static let gutter = dynamic(night: 0x4B5059, day: 0xAEB3C2)
    static let selection = dynamic(night: 0x214283, day: 0xA6D2FF)

    static func attributes(for token: SyntaxToken) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color(for: token)]
        switch token {
        case .heading: attributes[.font] = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold)
        case .comment, .emphasis: attributes[.font] = italic
        default: break
        }
        return attributes
    }

    private static let italic = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)

    private static func color(for token: SyntaxToken) -> NSColor {
        switch token {
        case .keyword: dynamic(night: 0xCF8E6D, day: 0x0033B3)
        case .string: dynamic(night: 0x6AAB73, day: 0x067D17)
        case .comment: dynamic(night: 0x7A7E85, day: 0x8C8C8C)
        case .number: dynamic(night: 0x2AACB8, day: 0x1750EB)
        case .type: dynamic(night: 0x6FAFBD, day: 0x008080)
        case .function: dynamic(night: 0x56A8F5, day: 0x00627A)
        case .property, .constant: dynamic(night: 0xC77DBB, day: 0x871094)
        case .attribute: dynamic(night: 0xB3AE60, day: 0x9E880D)
        case .operator, .punctuation, .emphasis: text
        case .heading: dynamic(night: 0xCF8E6D, day: 0x0033B3)
        case .link: dynamic(night: 0x548AF7, day: 0x2E55A3)
        }
    }

    private static func dynamic(night: UInt32, day: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = dark ? night : day
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
    }
}
