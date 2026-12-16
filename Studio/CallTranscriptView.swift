import AppKit
import Dictation
import Store
import SwiftUI

/// A call's transcript as one text (nimb's TranscriptTextView): it grows as people speak, and words can be selected
/// across lines, as in any document, to ask the agent about them — with the button by the transcript, ⌘⇧H or the
/// context menu. New words are added at the end, so a selection above them stays put.
struct CallTranscriptView: NSViewRepresentable {
    let lines: [MeetingLine]
    var live: [Speaker: String] = [:]
    /// Whether the minutes are shown before the lines; the floating panel leaves them out.
    var showsTimes = true
    /// The selected words, empty when there are none.
    @Binding var selection: String
    /// Asks for a hint on the selection.
    var onHint: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 8, height: 10)
        text.delegate = context.coordinator
        text.setAccessibilityLabel(String(localized: "Transcript"))
        context.coordinator.textView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let text = scroll.documentView as? NSTextView, let storage = text.textStorage else { return }
        let new = Self.render(lines: lines, live: live, showsTimes: showsTimes)
        guard !storage.isEqual(to: new) else { return }

        // Only what changed is replaced, from the start of its line on: what is above, and a selection in it, stays.
        let old = storage.string as NSString
        let fresh = new.string as NSString
        var common = 0
        let shortest = min(old.length, fresh.length)
        while common < shortest, old.character(at: common) == fresh.character(at: common) { common += 1 }
        let lineStart = common == 0 ? 0 : fresh.lineRange(for: NSRange(location: min(common, fresh.length) - 1, length: 0)).location
        let start = min(lineStart, old.length)

        let visible = scroll.contentView.documentVisibleRect
        let atBottom = visible.maxY >= text.bounds.height - 40
        let selected = text.selectedRange()

        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: start, length: old.length - start),
                                  with: new.attributedSubstring(from: NSRange(location: start, length: fresh.length - start)))
        storage.endEditing()

        if selected.length > 0, NSMaxRange(selected) <= start { text.setSelectedRange(selected) }
        if atBottom, text.selectedRange().length == 0 { text.scrollToEndOfDocument(nil) }
    }

    // MARK: The text

    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 7
        style.lineSpacing = 1
        return style
    }()

    static func render(lines: [MeetingLine], live: [Speaker: String], showsTimes: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for line in lines {
            append(Speaker(rawValue: line.speaker) ?? .others, line.text, at: showsTimes ? line.start : nil, isLive: false, into: result)
        }
        for speaker in [Speaker.others, .me] {
            if let text = live[speaker], !text.isEmpty { append(speaker, text, at: nil, isLive: true, into: result) }
        }
        return result
    }

    private static func append(_ speaker: Speaker, _ text: String, at start: Double?, isLive: Bool, into result: NSMutableAttributedString) {
        if let start {
            result.append(NSAttributedString(string: String(format: "%02d:%02d  ", Int(start) / 60, Int(start) % 60), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .paragraphStyle: paragraph,
            ]))
        }
        let name = speaker == .me ? String(localized: "Me") : String(localized: "Others")
        result.append(NSAttributedString(string: name + ": ", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: speaker == .me ? NSColor.controlAccentColor : NSColor.systemOrange,
            .paragraphStyle: paragraph,
        ]))
        result.append(NSAttributedString(string: text + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: isLive ? NSColor.secondaryLabelColor : NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]))
    }

    // MARK: Selection

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CallTranscriptView?
        weak var textView: NSTextView?

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            let range = text.selectedRange()
            let selected = range.length > 0 ? (text.string as NSString).substring(with: range) : ""
            let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
            // Not while SwiftUI is updating the view.
            DispatchQueue.main.async { [weak self] in
                if self?.parent?.selection != trimmed { self?.parent?.selection = trimmed }
            }
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            guard view.selectedRange().length > 0 else { return menu }
            let item = NSMenuItem(title: String(localized: "Hint for Selection"), action: #selector(hint), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
            return menu
        }

        @objc private func hint() { parent?.onHint() }
    }
}
