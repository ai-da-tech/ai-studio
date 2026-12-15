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
    /// A row that drags to another place among its navigator's, when the navigator allows, and takes another dropped
    /// on it. For a row with no buttons of its own: dragging takes every click.
    func reorderable(_ id: String) -> some View { modifier(Reorderable(id: id, drags: true, takes: true)) }
    /// What a connection's header is dragged by — its icon and name — leaving its chevron and buttons their clicks:
    /// dragging the whole header took them, so a connection no longer opened (the user, 2026-12-15).
    func reorderHandle(_ id: String) -> some View { modifier(Reorderable(id: id, drags: true, takes: false)) }
    /// Where another connection dropped lands: the whole header.
    func reorderTarget(_ id: String) -> some View { modifier(Reorderable(id: id, drags: false, takes: true)) }
}

private struct Reorderable: ViewModifier {
    let id: String
    let drags: Bool
    let takes: Bool
    @Environment(\.navigatorReorder) private var reorder

    func body(content: Content) -> some View {
        if let reorder, reorder.names.count > 1 {
            if drags {
                content.draggable(NavigatorReorder.prefix + id).modifier(DropTarget(id: id, reorder: reorder, on: takes))
            } else {
                content.modifier(DropTarget(id: id, reorder: reorder, on: takes))
            }
        } else {
            content
        }
    }
}

private struct DropTarget: ViewModifier {
    let id: String
    let reorder: NavigatorReorder
    let on: Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        if on {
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
