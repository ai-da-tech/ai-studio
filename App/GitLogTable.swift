import AppKit
import Environments
import StudioArt
import SwiftUI

/// The graph's colours, one per lane colour.
enum GitPalette {
    static let colors: [NSColor] = [NSColor(StudioColor.accent), .systemOrange, NSColor(StudioColor.success), .systemPurple,
                                    .systemPink, .systemTeal, .systemYellow, .systemRed, .systemIndigo, .systemBrown]
    static func color(_ index: Int) -> NSColor { colors[index % colors.count] }
}

/// The Log's commits in an AppKit table: rows are drawn, not laid out, and only the visible ones exist, so a
/// history of thousands of commits scrolls as smoothly as a short one. Columns: the graph with the branches and
/// tags at each commit and its subject, the author, the date and the hash.
struct GitLogTable: NSViewRepresentable {
    let entries: [GitLogEntry]
    /// The graph for each entry; nil when the rows are filtered and the lines no longer join up.
    let graph: [GitGraphRow]?
    let selection: GitLogEntry.ID?
    let select: (GitLogEntry.ID?) -> Void
    /// The commit's context menu.
    let menu: (GitLogEntry) -> [NSMenuItem]

    static let rowHeight: CGFloat = 24
    static let laneWidth: CGFloat = 14

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.style = .fullWidth
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        // The widths are this table's own: AppKit's autoresizing fought the fitting below and gave all the room to
        // the last column, the hash, leaving the author and date at their least.
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.backgroundColor = .clear
        for (id, title, width, least, most) in [("subject", String(localized: "Subject"), 240.0, 140.0, 10_000.0),
                                                ("author", String(localized: "Author"), 140, 60, 420),
                                                ("date", String(localized: "Date"), 120, 70, 260),
                                                ("hash", String(localized: "Hash"), 70, 50, 140)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.minWidth = least
            column.maxWidth = most
            column.width = width
            column.resizingMask = .userResizingMask
            table.addTableColumn(column)
        }
        // A new name: widths saved under the old ones were the broken ones (the author grew whenever the subject
        // was fitted narrower).
        table.autosaveName = "GitLogColumnWidths3"
        table.autosaveTableColumns = true
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        context.coordinator.table = table

        let scroll = FittingScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let table = coordinator.table else { return }
        if coordinator.entries != entries || coordinator.graph != graph {
            coordinator.entries = entries
            coordinator.graph = graph
            coordinator.updating = true
            table.reloadData()
            coordinator.updating = false
        }
        let row = selection.flatMap { id in entries.firstIndex { $0.id == id } }
        if table.selectedRow != (row ?? -1) {
            coordinator.updating = true
            if let row {
                table.selectRowIndexes([row], byExtendingSelection: false)
                table.scrollRowToVisible(row)
            } else {
                table.deselectAll(nil)
            }
            coordinator.updating = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: GitLogTable?
        weak var table: NSTableView?
        var entries: [GitLogEntry] = []
        var graph: [GitGraphRow]?
        /// Set while the table changes from here, so its selection change isn't sent back.
        var updating = false
        /// Set while a column's width is changed from here after a drag, so that change isn't taken as another.
        private var resizing = false

        /// A drag of a column's edge: the subject's edge gives to or takes from the author beside it, the others'
        /// from the subject — the columns always fill the width, nothing cut off at the end.
        func tableViewColumnDidResize(_ notification: Notification) {
            guard !resizing, let table, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
                  let old = notification.userInfo?["NSOldWidth"] as? CGFloat,
                  let scroll = table.enclosingScrollView as? FittingScrollView, !scroll.isFitting else { return }
            resizing = true
            defer { resizing = false }
            if column === table.tableColumns.first, table.tableColumns.count > 1 {
                let neighbour = table.tableColumns[1]
                let wanted = neighbour.width - (column.width - old)
                neighbour.width = min(max(wanted, neighbour.minWidth), neighbour.maxWidth)
            } else if let subject = table.tableColumns.first {
                // Another column grows into the subject, never past the subject's least width.
                let room = subject.width - subject.minWidth
                if column.width - old > room { column.width = old + max(room, 0) }
            }
            scroll.fit()
        }

        private static let dates: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            formatter.doesRelativeDateFormatting = true
            return formatter
        }()

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let column = tableColumn?.identifier.rawValue, entries.indices.contains(row) else { return nil }
            let entry = entries[row]
            if column == "subject" {
                let id = NSUserInterfaceItemIdentifier("subjectCell")
                let cell = tableView.makeView(withIdentifier: id, owner: nil) as? SubjectCell ?? SubjectCell()
                cell.identifier = id
                cell.show(entry, graph: graph?[row])
                return cell
            }
            let id = NSUserInterfaceItemIdentifier(column + "Cell")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? TextCell ?? TextCell(monospaced: column == "hash")
            cell.identifier = id
            switch column {
            case "author": cell.text = entry.author
            case "date": cell.text = Self.dates.string(from: entry.date)
            default: cell.text = entry.short
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            let row = table.selectedRow
            parent?.select(entries.indices.contains(row) ? entries[row].id : nil)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, entries.indices.contains(table.clickedRow), let parent else { return }
            let entry = entries[table.clickedRow]
            for item in parent.menu(entry) { menu.addItem(item) }
        }
    }
}

/// A plain text column's cell.
private final class TextCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    init(monospaced: Bool) {
        super.init(frame: .zero)
        label.font = monospaced ? .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular) : .systemFont(ofSize: NSFont.systemFontSize - 1)
        label.textColor = monospaced ? .tertiaryLabelColor : .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// The first column: the graph's lines and the commit's dot, the branches and tags there, and the subject —
/// all drawn in one pass.
private final class SubjectCell: NSTableCellView {
    private var entry: GitLogEntry?
    private var row: GitGraphRow?

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ entry: GitLogEntry, graph: GitGraphRow?) {
        self.entry = entry
        row = graph
        toolTip = entry.subject
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let entry else { return }
        let emphasized = backgroundStyle == .emphasized
        var x: CGFloat = 2
        if let row {
            drawGraph(row, entry: entry, emphasized: emphasized)
            // The text starts after this row's own lanes, as JetBrains' Log does.
            x = CGFloat(min(row.width, 16)) * GitLogTable.laneWidth + 8
        } else {
            x = 6
        }
        for ref in entry.refs {
            x += drawBadge(ref, at: x, emphasized: emphasized) + 4
            if x > bounds.width - 40 { break }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let color: NSColor = emphasized ? .alternateSelectedControlTextColor : entry.isMerge ? .secondaryLabelColor : .labelColor
        let text = NSAttributedString(string: entry.subject, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize - 1), .foregroundColor: color, .paragraphStyle: paragraph,
        ])
        let height = text.size().height
        guard bounds.width - x > 12 else { return }
        text.draw(with: NSRect(x: x + 2, y: (bounds.height - height) / 2, width: max(bounds.width - x - 4, 0), height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawGraph(_ row: GitGraphRow, entry: GitLogEntry, emphasized: Bool) {
        let lane = GitLogTable.laneWidth
        func x(_ index: Int) -> CGFloat { CGFloat(index) * lane + lane / 2 + 4 }
        // Flipped: false, so y grows upwards; the row above is at the top.
        let top = bounds.height, middle = bounds.height / 2
        for line in row.lines {
            let (from, to) = line.half == .top ? (top, middle) : (middle, CGFloat(0))
            let path = NSBezierPath()
            path.lineWidth = 1.6
            path.move(to: NSPoint(x: x(line.from), y: from))
            if line.from == line.to {
                path.line(to: NSPoint(x: x(line.to), y: to))
            } else {
                let bend = (from - to) * 0.6
                path.curve(to: NSPoint(x: x(line.to), y: to),
                           controlPoint1: NSPoint(x: x(line.from), y: from - bend),
                           controlPoint2: NSPoint(x: x(line.to), y: to + bend))
            }
            GitPalette.color(line.color).setStroke()
            path.stroke()
        }
        let isHead = entry.refs.contains { $0.hasPrefix("HEAD") }
        let radius: CGFloat = isHead ? 5 : 3.5
        let dot = NSBezierPath(ovalIn: NSRect(x: x(row.column) - radius, y: middle - radius, width: radius * 2, height: radius * 2))
        let color = GitPalette.color(row.color)
        if entry.isMerge {
            (emphasized ? NSColor.selectedContentBackgroundColor : NSColor.textBackgroundColor).setFill()
            dot.fill()
            dot.lineWidth = 1.6
            color.setStroke()
            dot.stroke()
        } else {
            color.setFill()
            dot.fill()
            if isHead {
                dot.lineWidth = 1.5
                NSColor.textBackgroundColor.setStroke()
                dot.stroke()
            }
        }
    }

    /// Draws a ref's badge at `x` and returns its width.
    private func drawBadge(_ ref: String, at x: CGFloat, emphasized: Bool) -> CGFloat {
        let (name, symbol, color) = GitRefLook.of(ref)
        let tint = emphasized ? NSColor.alternateSelectedControlTextColor : color
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        let text = NSAttributedString(string: name, attributes: [.font: font, .foregroundColor: tint])
        let textSize = text.size()
        let iconSize: CGFloat = 10
        let width = min(4 + iconSize + 3 + textSize.width + 5, 220)
        let height: CGFloat = 16
        let rect = NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height)
        (emphasized ? NSColor.white.withAlphaComponent(0.2) : color.withAlphaComponent(0.15)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold).applying(.init(paletteColors: [tint]))) {
            let size = image.size
            image.draw(in: NSRect(x: rect.minX + 4 + (iconSize - size.width) / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: name, attributes: [.font: font, .foregroundColor: tint, .paragraphStyle: paragraph])
            .draw(with: NSRect(x: rect.minX + 4 + iconSize + 3, y: rect.midY - textSize.height / 2, width: rect.width - iconSize - 12, height: textSize.height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return width
    }
}

/// How a branch or tag at a commit looks, as git decorates it: `HEAD -> main`, `origin/main`, `tag: v1.0`.
enum GitRefLook {
    static func of(_ ref: String) -> (name: String, symbol: String, color: NSColor) {
        if ref.hasPrefix("HEAD -> ") { return (String(ref.dropFirst("HEAD -> ".count)), "checkmark.circle.fill", NSColor(StudioColor.accent)) }
        if ref == "HEAD" { return ("HEAD", "smallcircle.filled.circle", NSColor(StudioColor.accent)) }
        if ref.hasPrefix("tag: ") { return (String(ref.dropFirst("tag: ".count)), "tag", .systemOrange) }
        if ref.contains("/") { return (ref, "cloud", .systemPurple) }
        return (ref, "arrow.triangle.branch", NSColor(StudioColor.success))
    }
}

/// Keeps the table's columns within the visible width: the subject takes what the others leave. Fitted again only
/// when the width changes — fitting on every layout took back each drag of the subject's edge.
final class FittingScrollView: NSScrollView {
    private var fittedWidth: CGFloat = 0
    /// Set while the subject is fitted from here: that is no drag, so the author mustn't take what the subject gave
    /// up — it did, and a commit's details opening left the subject at its least and the author half the log.
    private(set) var isFitting = false

    override func tile() {
        super.tile()
        guard abs(contentView.bounds.width - fittedWidth) > 0.5 else { return }
        fittedWidth = contentView.bounds.width
        fit()
    }

    /// The subject's width made what the other columns leave.
    func fit() {
        guard let table = documentView as? NSTableView, let subject = table.tableColumns.first else { return }
        isFitting = true
        defer { isFitting = false }
        // Narrow, the author gives up its room before the subject goes below twice its least width.
        if table.tableColumns.count > 1 {
            let author = table.tableColumns[1]
            let others = table.tableColumns.dropFirst().reduce(0) { $0 + $1.width + table.intercellSpacing.width }
            let short = subject.minWidth * 2 - (contentView.bounds.width - others - table.intercellSpacing.width)
            if short > 0, author.width > 140 { author.width = max(140, author.width - short) }
        }
        let others = table.tableColumns.dropFirst().reduce(0) { $0 + $1.width + table.intercellSpacing.width }
        let width = max(contentView.bounds.width - others - table.intercellSpacing.width, subject.minWidth)
        if abs(subject.width - width) > 0.5 { subject.width = width }
    }
}
