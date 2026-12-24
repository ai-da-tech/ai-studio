import AppKit
import CodeEditSourceEditor

/// A transparent layer over visible text. Never inserts characters into the document.
@MainActor final class EditorGuides: NSView {
    weak var marks: DebugMarks?
    weak var controller: TextViewController?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func attach(_ controller: TextViewController) {
        guard let view = controller.textView, let clip = controller.scrollView?.contentView else { return }
        self.controller = controller
        view.addSubview(self, positioned: .below, relativeTo: nil)
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSView.frameDidChangeNotification, object: view)
        refresh()
    }

    @objc func refresh() {
        guard let view = superview else { return }
        let visible = view.visibleRect
        if frame != visible { frame = visible }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let controller, let view = controller.textView, let layout = view.layoutManager,
              let first = layout.textLineForPosition(frame.minY), let cursor = controller.cursorPositions.first?.range else { return }
        let text = view.textStorage.mutableString
        guard cursor.upperBound <= text.length else { return }
        let defaults = UserDefaults.standard
        let guides = defaults.object(forKey: "editor.guides") as? Bool ?? true
        let rainbow = defaults.bool(forKey: "editor.rainbow")
        let highlights = defaults.object(forKey: "editor.occurrences") as? Bool ?? true
        let sticky = defaults.bool(forKey: "editor.sticky")
        let tab = max(1, defaults.object(forKey: EditorSettings.Key.tabWidth) as? Int ?? EditorSettings.Defaults.tabWidth)
        let width = (" " as NSString).size(withAttributes: [.font: controller.font]).width
        func identifier(_ i: Int) -> Bool {
            guard i >= 0, i < text.length, let u = Unicode.Scalar(text.character(at: i)) else { return false }
            return u == "_" || CharacterSet.alphanumerics.contains(u)
        }
        var a = cursor.location, b = cursor.upperBound
        if cursor.length == 0 && highlights {
            while a > 0 && cursor.location - a < 100 && identifier(a - 1) { a -= 1 }
            while b < text.length && b - a < 100 && identifier(b) { b += 1 }
        }
        let needle = highlights && b > a && b - a < 100 ? text.substring(with: NSRange(location: a, length: b - a)) : ""
        func indent(_ range: NSRange) -> Int {
            var n = 0
            for i in range.location..<min(range.upperBound, range.location + 256) {
                switch text.character(at: i) {
                case 32: n += 1
                case 9: n += tab - n % tab
                default: return n
                }
            }
            return n
        }
        let active = indent(text.lineRange(for: NSRange(location: cursor.location, length: 0)))
        let colors: [NSColor] = [.systemOrange, .systemPurple, .systemTeal, .systemPink]
        var depth = indent(first.range) / tab
        let origin = frame.origin
        var left: CGFloat = 0
        var budget = 1000
        for i in first.index..<min(layout.lineCount, first.index + 300) {
            guard let row = layout.textLineForIndex(i), row.yPos < frame.maxY, row.range.upperBound <= text.length else { break }
            let range = row.range
            let y = row.yPos - origin.y
            guard let start = layout.rectForOffset(range.location) else { continue }
            left = start.minX - origin.x
            if guides {
                for column in stride(from: 0, to: min(160, indent(range)), by: tab) {
                    let highlighted = active > 0 && column == active - tab
                    (highlighted ? NSColor.controlAccentColor.withAlphaComponent(0.5) : .separatorColor).setFill()
                    NSRect(x: left + width * CGFloat(column), y: y, width: 1, height: row.height).fill()
                }
            }
            guard range.length < 4096 else { continue }
            if !needle.isEmpty {
                var span = range
                while span.length > 0 && budget > 0 {
                    let hit = text.range(of: needle, options: .literal, range: span)
                    guard hit.location != NSNotFound else { break }
                    span = .init(location: hit.upperBound, length: range.upperBound - hit.upperBound)
                    if cursor.length == 0 && (identifier(hit.location - 1) || identifier(hit.upperBound)) { continue }
                    budget -= 1
                    guard let l = layout.rectForOffset(hit.location), let r = layout.rectForOffset(hit.upperBound),
                          l.minY == r.minY, r.minX > l.minX else { continue }
                    NSColor.controlAccentColor.withAlphaComponent(0.17).setFill()
                    NSRect(x: l.minX - origin.x, y: l.minY - origin.y, width: r.minX - l.minX, height: l.height).fill()
                }
            }
            if rainbow {
                for index in range.location..<range.upperBound where budget > 0 {
                    let c = text.character(at: index)
                    let open = c == 40 || c == 91 || c == 123
                    guard open || c == 41 || c == 93 || c == 125 else { continue }
                    if !open { depth = max(0, depth - 1) }
                    budget -= 1
                    if let rect = layout.rectForOffset(index) {
                        colors[depth % colors.count].withAlphaComponent(0.28).setFill()
                        NSRect(x: rect.minX - origin.x, y: rect.minY - origin.y, width: width, height: rect.height).fill()
                    }
                    if open { depth += 1 }
                }
            }
            let author = NSLocationInRange(cursor.location, range) || (cursor.location == text.length && i == layout.lineCount - 1)
                ? marks?.authors[i] : nil
            if author != nil || marks?.hints[i] != nil {
                let hint = [marks?.hints[i], author].compactMap { $0 }.joined(separator: "  ·  ")
                var end = range.upperBound
                while end > range.location && [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
                if let rect = layout.rectForOffset(end) {
                    (hint as NSString).draw(at: .init(x: rect.maxX + width * 2 - origin.x, y: rect.minY - origin.y),
                                            withAttributes: [.font: NSFont.systemFont(ofSize: max(10, controller.font.pointSize - 1)),
                                                             .foregroundColor: NSColor.secondaryLabelColor])
                }
            }
        }
        if sticky && first.index > 0 && !NSLocationInRange(cursor.location, first.range) {
            var offset = first.range.location
            var level = indent(first.range)
            var titles: [String] = []
            for _ in 0..<300 {
                guard offset > 0, level > 0, titles.count < 2 else { break }
                let previous = text.lineRange(for: .init(location: offset - 1, length: 1))
                offset = previous.location
                guard previous.length < 500, indent(previous) < level else { continue }
                let title = text.substring(with: previous).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }
                level = indent(previous)
                if title.contains("{") || title.hasSuffix(":") { titles.append(title) }
            }
            if !titles.isEmpty {
                let h = ceil(controller.font.pointSize + 6)
                NSColor.windowBackgroundColor.withAlphaComponent(0.98).setFill()
                NSRect(x: 0, y: 0, width: bounds.width, height: h * CGFloat(titles.count)).fill()
                for (i, title) in titles.reversed().enumerated() {
                    (title as NSString).draw(at: .init(x: max(4, left), y: h * CGFloat(i) + 1),
                                              withAttributes: [.font: controller.font, .foregroundColor: NSColor.labelColor])
                }
            }
        }
    }
}
