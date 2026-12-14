import AppKit
import CodeEditing
import Environments
import StudioArt
import SwiftUI

/// One line of a diff as `DiffText` draws it: its text and colours, the band behind it and the numbers beside it.
/// A filler (`kind == nil`) keeps the other column's line company in side by side.
struct DiffTextLine {
    var text: String
    var kind: DiffLine.Kind?
    var oldNumber: Int?
    var newNumber: Int?
    var runs: [SyntaxRun]?

    init(_ line: DiffLine, runs: [SyntaxRun]?) {
        text = line.text
        kind = line.kind
        oldNumber = line.oldNumber
        newNumber = line.newNumber
        self.runs = runs
    }

    init(filler: Void = ()) {
        text = ""
        kind = nil
    }
}

/// A diff as one text, as an editor shows it (the user, 2026-12-14: several lines couldn't be selected in a diff —
/// each line was a text of its own): lines are selected across and copied with ⌘C, the numbers, the `+` and `−`
/// and the lines' bands drawn beside and behind the text, so a copy is the code alone.
struct DiffText: NSViewRepresentable {
    let lines: [DiffTextLine]
    /// Which numbers the gutter shows: both files', or one side's in side by side.
    var numbers: Numbers = .both
    /// Scrolls to this line when its id changes.
    var scroll: DiffScroll?
    /// The other column, whose scrolling follows this one's (side by side).
    var linked: DiffScrollLink?
    /// Changes when the lines do: compared instead of every line on each redraw.
    var version: String?
    @Environment(\.colorScheme) private var scheme

    enum Numbers { case both, old, new }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let text = DiffTextView(frame: .zero, textContainer: container)
        text.isEditable = false
        text.isSelectable = true
        // Rich: plain text would drop the colours.
        text.isRichText = true
        text.importsGraphics = false
        text.drawsBackground = false
        text.isHorizontallyResizable = true
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 0, height: 6)
        text.usesFindBar = true
        text.isIncrementalSearchingEnabled = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = text
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.text = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let dark = scheme == .dark
        // The colours come a moment after the text: a line's runs count too.
        let shown = version.map { [$0, String(lines.count)] } ?? lines.map { "\($0.runs?.count ?? -1)|\($0.text)" }
        if coordinator.shown != shown || coordinator.dark != dark || coordinator.numbers != numbers {
            coordinator.shown = shown
            coordinator.dark = dark
            coordinator.numbers = numbers
            fill(coordinator, dark: dark)
        }
        linked?.attach(scroll)
        if let scroll = self.scroll, scroll.id != coordinator.scrolledTo {
            coordinator.scrolledTo = scroll.id
            coordinator.reveal(line: scroll.line)
        }
    }

    private func fill(_ coordinator: Coordinator, dark: Bool) {
        guard let text = coordinator.text, let storage = text.textStorage else { return }
        let font = CodeFont.ns(0)
        let digits = max(3, String(lines.compactMap { max($0.oldNumber ?? 0, $0.newNumber ?? 0) }.max() ?? 0).count)
        let numberWidth = ceil(("0" as NSString).size(withAttributes: [.font: font]).width) * CGFloat(digits) + 10
        let columns: CGFloat = numbers == .both ? 2 : 1
        let gutter = numberWidth * columns + (numbers == .both ? 18 : 6)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        // A tab four characters wide, as the rows had it, keeping the text — and its colours' ranges — as it is.
        paragraph.tabStops = []
        paragraph.defaultTabInterval = ceil(("0" as NSString).size(withAttributes: [.font: font]).width) * 4
        // The gutter is the container's inset: a paragraph indent made a resizable text view shift its origin left
        // by as much, the text over the numbers.
        text.textContainerInset = NSSize(width: gutter, height: 6)
        let plain = JetBrainsTheme.color(for: nil, dark: dark)
        let result = NSMutableAttributedString()
        var starts: [Int] = []
        for (index, line) in lines.enumerated() {
            starts.append(result.length)
            let piece = NSMutableAttributedString(string: line.text, attributes: [.font: font, .foregroundColor: plain, .paragraphStyle: paragraph])
            if line.kind == .hunk || line.kind == .note {
                piece.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: 0, length: piece.length))
            } else if let runs = line.runs {
                for run in runs where run.range.upperBound <= piece.length {
                    let range = NSRange(location: run.range.lowerBound, length: run.range.count)
                    piece.addAttribute(.foregroundColor, value: JetBrainsTheme.color(for: run.kind, dark: dark), range: range)
                    if run.kind == .comment { piece.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask), range: range) }
                }
            }
            result.append(piece)
            if index < lines.count - 1 { result.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: paragraph])) }
        }
        text.starts = starts
        text.lines = lines
        text.numbers = numbers
        text.numberWidth = numberWidth
        text.gutterFont = font
        let selected = text.selectedRanges
        storage.setAttributedString(result)
        // The colours arriving keep what was selected.
        if let first = selected.first?.rangeValue, NSMaxRange(first) <= result.length { text.selectedRanges = selected } else {
            text.setSelectedRange(NSRange(location: 0, length: 0))
        }
        text.needsDisplay = true
    }

    @MainActor final class Coordinator {
        weak var text: DiffTextView?
        var shown: [String]?
        var dark = false
        var numbers: Numbers = .both
        var scrolledTo: UUID?

        /// The line at the top, as a change jumped to.
        func reveal(line: Int) {
            guard let text, let layout = text.layoutManager, line < text.starts.count, let container = text.textContainer else { return }
            layout.ensureLayout(for: container)
            let glyph = layout.glyphIndexForCharacter(at: text.starts[line])
            let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            guard let clip = text.enclosingScrollView?.contentView else { return }
            let y = max(0, rect.minY + text.textContainerInset.height - 6)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
            }
            text.enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }
}

/// A line to scroll to, asked for anew each time.
struct DiffScroll: Equatable {
    let line: Int
    let id = UUID()
}

/// The two columns of side by side scroll together: either one moves the other.
@MainActor final class DiffScrollLink {
    private var views: [NSScrollView] = []
    private var syncing = false

    func attach(_ scroll: NSScrollView) {
        guard !views.contains(where: { $0 === scroll }) else { return }
        views.removeAll { $0.window == nil && $0.superview == nil }
        views.append(scroll)
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self, weak scroll] _ in
            MainActor.assumeIsolated {
                guard let self, let scroll else { return }
                self.follow(scroll)
            }
        }
    }

    private func follow(_ source: NSScrollView) {
        guard !syncing else { return }
        syncing = true
        let y = source.contentView.bounds.minY
        for other in views where other !== source && other.contentView.bounds.minY != y {
            other.contentView.setBoundsOrigin(NSPoint(x: other.contentView.bounds.minX, y: y))
            other.reflectScrolledClipView(other.contentView)
        }
        syncing = false
    }
}

/// Draws each line's band across the whole width under its text and selection, and its numbers and marker in the
/// gutter the container's inset leaves — the view's own drawing, as the layout manager's is kept to the text.
final class DiffTextView: NSTextView {
    var starts: [Int] = []
    var lines: [DiffTextLine] = []
    var numbers: DiffText.Numbers = .both
    var numberWidth: CGFloat = 40
    var gutterFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private func line(at character: Int) -> Int? {
        guard !starts.isEmpty else { return nil }
        var low = 0, high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= character { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The lines' fragments within `rect`, across the view, with the line each belongs to and whether it starts it.
    private func fragments(in rect: NSRect, _ body: (NSRect, Int, Bool) -> Void) {
        guard let layoutManager, let textContainer else { return }
        let origin = textContainerOrigin
        let glyphs = layoutManager.glyphRange(forBoundingRect: NSRect(x: 0, y: rect.minY - origin.y, width: 1e7, height: rect.height), in: textContainer)
        var found: [(NSRect, Int)] = []
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            found.append((fragment, layoutManager.characterIndexForGlyph(at: range.location)))
        }
        for (fragment, character) in found {
            guard let index = line(at: character), index < lines.count else { continue }
            body(NSRect(x: rect.minX, y: fragment.minY + origin.y, width: rect.width, height: fragment.height), index, starts[index] == character)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        fragments(in: rect) { band, index, _ in
            guard let color = Self.band(for: self.lines[index].kind) else { return }
            color.setFill()
            band.fill()
        }
        // The numbers too: the gutter holds no text, nothing is drawn over them.
        let numberColor = NSColor.tertiaryLabelColor
        let font = gutterFont, numberWidth = numberWidth
        fragments(in: rect) { rect, index, starts in
            guard starts else { return }
            let line = self.lines[index]
            func number(_ value: Int?, column: Int) {
                guard let value else { return }
                let string = NSAttributedString(string: String(value), attributes: [.font: font, .foregroundColor: numberColor])
                let size = string.size()
                string.draw(at: NSPoint(x: numberWidth * CGFloat(column + 1) - 8 - size.width, y: rect.minY + (rect.height - size.height) / 2))
            }
            switch self.numbers {
            case .both:
                number(line.oldNumber, column: 0)
                number(line.newNumber, column: 1)
                let marker = line.kind == .added ? "+" : line.kind == .removed ? "−" : ""
                if !marker.isEmpty {
                    let color = line.kind == .added ? NSColor(StudioColor.success) : NSColor(StudioColor.failure)
                    let string = NSAttributedString(string: marker, attributes: [.font: font, .foregroundColor: color])
                    string.draw(at: NSPoint(x: numberWidth * 2 + 3, y: rect.minY + (rect.height - string.size().height) / 2))
                }
            case .old: number(line.oldNumber, column: 0)
            case .new: number(line.newNumber, column: 0)
            }
        }
    }

    private static func band(for kind: DiffLine.Kind?) -> NSColor? {
        switch kind {
        case .added: NSColor(StudioColor.success).withAlphaComponent(0.13)
        case .removed: NSColor(StudioColor.failure).withAlphaComponent(0.13)
        case .hunk: NSColor(StudioColor.accent).withAlphaComponent(0.08)
        case nil: NSColor.secondaryLabelColor.withAlphaComponent(0.05)
        default: nil
        }
    }
}
