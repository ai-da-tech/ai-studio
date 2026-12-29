import AppKit
import CodeEditSourceEditor

/// A transparent layer over visible text. Never inserts characters into the document.
@MainActor final class EditorGuides: NSView {
    weak var marks: DebugMarks?
    weak var controller: TextViewController?
    override var isFlipped: Bool { true }
    private var links: [(NSRect, DebugMarks.Lens)] = []
    private(set) var visibleLines: ClosedRange<Int>?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return links.contains { $0.0.contains(local) } ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        links.first { $0.0.contains(point) }?.1.open()
    }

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
        if let layout = controller?.textView?.layoutManager,
           let first = layout.textLineForPosition(visible.minY)?.index {
            let last = layout.textLineForPosition(visible.maxY)?.index ?? (layout.lineCount - 1)
            let lines = first...max(first, last)
            if lines != visibleLines {
                visibleLines = lines
                Task { @MainActor [weak self] in
                    guard let self, self.visibleLines == lines else { return }
                    self.marks?.scrolled?(lines)
                }
            }
        }
        links.removeAll()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        links.removeAll()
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
        if guides, let spans = marks?.widgetSpans, let last = visibleLines?.upperBound {
            for span in spans where span.start < last && span.end >= first.index {
                guard let start = layout.textLineForIndex(span.start), let end = layout.textLineForIndex(span.end),
                      start.range.upperBound <= text.length, let rect = layout.rectForOffset(start.range.location) else { continue }
                let x = rect.minX - origin.x + width * CGFloat(indent(start.range))
                let top = start.yPos + start.height - origin.y
                let bottom = end.yPos + end.height / 2 - origin.y
                NSColor.systemTeal.withAlphaComponent(0.65).setFill()
                NSRect(x: x, y: top, width: 1.5, height: bottom - top).fill()
                NSRect(x: x, y: bottom, width: width * 0.6, height: 1.5).fill()
            }
        }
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
            if marks?.showFlutterColors == true {
                for preview in FlutterColor.previews(in: text.substring(with: range)) {
                    guard let l = layout.rectForOffset(range.location + preview.range.location),
                          let r = layout.rectForOffset(range.location + preview.range.upperBound), l.minY == r.minY else { continue }
                    func channel(_ shift: Int) -> CGFloat { CGFloat((preview.argb >> shift) & 255) / 255 }
                    NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: channel(24)).setFill()
                    NSRect(x: l.minX - origin.x, y: l.maxY - origin.y - 3, width: r.minX - l.minX, height: 3).fill()
                }
            }
            if highlights, cursor.length == 0, let semantic = marks?.highlights {
                for hit in semantic[i] ?? [] where hit.upperBound <= range.length {
                    guard let l = layout.rectForOffset(range.location + hit.location),
                          let r = layout.rectForOffset(range.location + hit.upperBound),
                          l.minY == r.minY, r.minX > l.minX else { continue }
                    NSColor.controlAccentColor.withAlphaComponent(0.17).setFill()
                    NSRect(x: l.minX - origin.x, y: l.minY - origin.y, width: r.minX - l.minX, height: l.height).fill()
                }
            } else if !needle.isEmpty {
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
            let lenses = marks?.lenses[i] ?? []
            if author != nil || marks?.hints[i] != nil || !lenses.isEmpty {
                let hint = [marks?.hints[i], author].compactMap { $0 }.joined(separator: "  ·  ")
                var end = range.upperBound
                while end > range.location && [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
                if let rect = layout.rectForOffset(end) {
                    var point = NSPoint(x: rect.maxX + width * 2 - origin.x, y: rect.minY - origin.y)
                    let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.controlAccentColor]
                    for lens in lenses {
                        let label = lens.title as NSString
                        let size = label.size(withAttributes: style)
                        label.draw(at: point, withAttributes: style)
                        links.append((NSRect(origin: point, size: size), lens))
                        point.x += size.width + 10
                    }
                    (hint as NSString).draw(at: point,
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
