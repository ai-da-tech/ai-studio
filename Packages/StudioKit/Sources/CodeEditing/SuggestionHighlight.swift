import AppKit

/// Marks the chosen completion. CodeEdit paints the selected row in the editor's background colour, which in a
/// dark theme is the list's own: the arrow keys moved the choice without it showing. A rounded mark goes under
/// the chosen row instead, kept up as the choice moves and the list scrolls.
@MainActor
enum SuggestionHighlight {
    private static var observers: [any NSObjectProtocol] = []

    static let color = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0x2E / 255, green: 0x43 / 255, blue: 0x6E / 255, alpha: 1)
            : NSColor(srgbRed: 0xD5 / 255, green: 0xE1 / 255, blue: 0xFF / 255, alpha: 1)
    }

    static func install() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSTableView.selectionDidChangeNotification, object: nil, queue: .main) { note in
            // Posted on the main queue, where the table lives.
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let table = object as? NSTableView, isSuggestionList(table) else { return }
                mark(table)
                follow(table)
            }
        })
    }

    private static func isSuggestionList(_ table: NSTableView) -> Bool {
        guard let delegate = table.delegate else { return false }
        return String(describing: type(of: delegate)) == "SuggestionViewController"
    }

    /// The lists whose scrolling is followed.
    private static var followed: Set<ObjectIdentifier> = []

    private static func follow(_ table: NSTableView) {
        guard let clip = table.enclosingScrollView?.contentView, followed.insert(ObjectIdentifier(table)).inserted else { return }
        clip.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak table] _ in
            MainActor.assumeIsolated { if let table { mark(table) } }
        })
    }

    private static func mark(_ table: NSTableView) {
        let chosen = table.selectedRow
        table.enumerateAvailableRowViews { row, index in
            let existing = row.subviews.first { $0 is Mark } as? Mark
            guard index == chosen else {
                existing?.isHidden = true
                return
            }
            let mark = existing ?? {
                let made = Mark()
                row.addSubview(made, positioned: .below, relativeTo: row.subviews.first)
                return made
            }()
            mark.isHidden = false
            mark.frame = row.bounds.insetBy(dx: 5, dy: 0)
            mark.autoresizingMask = [.width, .height]
        }
    }

    private final class Mark: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = 5
        }

        required init?(coder: NSCoder) { fatalError() }

        override func updateLayer() {
            layer?.backgroundColor = SuggestionHighlight.color.cgColor
        }

        override var wantsUpdateLayer: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
