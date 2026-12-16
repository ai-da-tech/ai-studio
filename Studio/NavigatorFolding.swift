import AppKit
import Observation
import SwiftUI

/// Which connections and clusters are open in the Databases and Kubernetes navigators: each folded until the user
/// opens it, and kept as the user left it between launches.
@MainActor
@Observable
final class NavigatorFolding {
    static let shared = NavigatorFolding()
    static let key = "NavigatorOpen"

    /// `kind|name` of each open one.
    private(set) var open: Set<String>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        open = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func isOpen(_ kind: String, _ name: String) -> Bool { open.contains("\(kind)|\(name)") }

    func set(_ kind: String, _ name: String, open isOpen: Bool) {
        let id = "\(kind)|\(name)"
        guard open.contains(id) != isOpen else { return }
        if isOpen { open.insert(id) } else { open.remove(id) }
        defaults.set(open.sorted(), forKey: Self.key)
    }

    func binding(_ kind: String, _ name: String) -> Binding<Bool> {
        Binding(get: { self.isOpen(kind, name) }, set: { self.set(kind, name, open: $0) })
    }
}

/// The order the user dragged connections, clusters and servers into, a list each kind — `db`, `kube`, `servers`
/// — kept between launches. One not in it yet comes after those that are, in the order it came.
@MainActor
@Observable
final class NavigatorOrder {
    static let shared = NavigatorOrder()
    static let key = "NavigatorOrder"

    private(set) var orders: [String: [String]]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        orders = defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
        #if DEBUG
        // A demo copy moves a row as a drop does, told from outside: the notification's object is
        // `kind|dragged|target|name,name,…` — to check the navigator after a drag without the mouse.
        if UserDefaults.standard.bool(forKey: "StudioDemo") {
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name("tech.ai-da.studio.demo.reorder"), object: nil, queue: .main) { note in
                let parts = (note.object as? String ?? "").split(separator: "|").map(String.init)
                guard parts.count == 4 else { return }
                MainActor.assumeIsolated {
                    withAnimation(.snappy) { NavigatorOrder.shared.move(parts[1], onto: parts[2], among: parts[3].split(separator: ",").map(String.init), parts[0]) }
                }
            }
        }
        #endif
    }

    func sorted<Item>(_ items: [Item], _ kind: String, name: (Item) -> String) -> [Item] {
        let order = orders[kind] ?? []
        return items.enumerated().sorted { a, b in
            let first = order.firstIndex(of: name(a.element)) ?? Int.max
            let second = order.firstIndex(of: name(b.element)) ?? Int.max
            return first != second ? first < second : a.offset < b.offset
        }.map(\.element)
    }

    /// Puts `dragged` where `target` is among `names`, as they show now: after it when dragged down, before it
    /// when dragged up.
    func move(_ dragged: String, onto target: String, among names: [String], _ kind: String) {
        guard dragged != target, let from = names.firstIndex(of: dragged), let to = names.firstIndex(of: target) else { return }
        var list = names
        list.remove(at: from)
        let place = list.firstIndex(of: target)! + (from < to ? 1 : 0)
        list.insert(dragged, at: place)
        orders[kind] = list + (orders[kind] ?? []).filter { !list.contains($0) }
        defaults.set(orders, forKey: Self.key)
    }
}

/// What a navigator's rows are reordered among: the kind their order is kept under and the names as they show.
struct NavigatorReorder: Equatable {
    let kind: String
    let names: [String]
    static let prefix = "ai-studio-navigator-row:"
}

extension EnvironmentValues {
    /// Set on a navigator whose connections, clusters or servers the user may drag into an order of their own.
    @Entry var navigatorReorder: NavigatorReorder?
}

extension View {
    /// What a connection's header is dragged by — its icon and name — leaving its chevron and buttons their clicks.
    /// A click without a drag does `click`, as opening the connection.
    func reorderHandle(_ id: String, click: (() -> Void)? = nil) -> some View { modifier(ReorderHandle(id: id, click: click)) }
    /// Where another connection dropped lands: the whole header.
    func reorderTarget(_ id: String) -> some View { modifier(DropTarget(id: id)) }
}

extension NavigatorOrder {
    /// Moves rows as a list's own `onMove` gives them, among `names` as they show.
    func move(fromOffsets source: IndexSet, toOffset destination: Int, among names: [String], _ kind: String) {
        var list = names
        list.move(fromOffsets: source, toOffset: destination)
        orders[kind] = list + (orders[kind] ?? []).filter { !list.contains($0) }
        defaults.set(orders, forKey: Self.key)
    }
}

private struct ReorderHandle: ViewModifier {
    let id: String
    let click: (() -> Void)?
    @Environment(\.navigatorReorder) private var reorder

    func body(content: Content) -> some View {
        if let reorder, reorder.names.count > 1 {
            content.overlay { NavigatorDragSource(payload: NavigatorReorder.prefix + id, click: click) }
        } else if let click {
            content.contentShape(Rectangle()).onTapGesture(perform: click)
        } else {
            content
        }
    }
}

private struct DropTarget: ViewModifier {
    let id: String
    @Environment(\.navigatorReorder) private var reorder
    @State private var targeted = false

    func body(content: Content) -> some View {
        if let reorder, reorder.names.count > 1 {
            content
                .dropDestination(for: String.self) { items, _ in
                    guard let item = items.first, item.hasPrefix(NavigatorReorder.prefix) else { return false }
                    withAnimation(.snappy) {
                        NavigatorOrder.shared.move(String(item.dropFirst(NavigatorReorder.prefix.count)), onto: id, among: reorder.names, reorder.kind)
                    }
                    return true
                } isTargeted: { targeted = $0 }
                .overlay(alignment: .top) {
                    if targeted { Rectangle().fill(.tint).frame(height: 2).allowsHitTesting(false) }
                }
        } else {
            content
        }
    }
}

/// Starts AppKit's drag from a view that takes the mouse itself. SwiftUI's `.draggable` in a list's section header
/// let the list's NSTableView run its own mouse tracking too, and the drag took the mouse-up it waited for: after
/// one drag the app stopped answering (the user, 2026-12-16 — Kubernetes and Databases).
private struct NavigatorDragSource: NSViewRepresentable {
    let payload: String
    let click: (() -> Void)?

    func makeNSView(context: Context) -> DragSourceView { DragSourceView() }

    func updateNSView(_ view: DragSourceView, context: Context) {
        view.payload = payload
        view.click = click
    }
}

final class DragSourceView: NSView, NSDraggingSource {
    var payload = ""
    var click: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = event.locationInWindow
        // Its own short tracking: a click, or a drag once the mouse moves a few points.
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            if next.type == .leftMouseUp {
                if let click {
                    click()
                } else {
                    // The list's own click, as if this view weren't here: it gets the mouse-up it will wait for.
                    window.postEvent(next, atStart: true)
                    super.mouseDown(with: event)
                }
                return
            }
            if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) > 3 {
                let item = NSDraggingItem(pasteboardWriter: payload as NSString)
                item.setDraggingFrame(bounds, contents: snapshot())
                beginDraggingSession(with: [item], event: event, source: self)
                return
            }
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Whatever the drop asks: SwiftUI's drop destinations propose a copy.
        context == .withinApplication ? [.copy, .move, .generic] : []
    }

    /// What is under it — the icon and name — as the picture dragged.
    private func snapshot() -> NSImage {
        guard let content = window?.contentView else { return NSImage(size: bounds.size) }
        let rect = convert(bounds, to: content)
        guard let rep = content.bitmapImageRepForCachingDisplay(in: rect) else { return NSImage(size: bounds.size) }
        content.cacheDisplay(in: rect, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
