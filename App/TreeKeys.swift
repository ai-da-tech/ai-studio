import AppKit
import SwiftUI

// The keys every tree answers, as Finder's and Xcode's: ↑ ↓ move, → opens, ← closes or goes up to the parent (the
// list does these itself), ⌥→ ⌥← open or close the chosen item with all inside it, ⌥⌘→ ⌥⌘← open or close the whole
// tree — the connection and cluster headers too. ⌘⇧E (View → Focus the Navigator) puts the keys in the page's
// navigator, or in the window's sidebar where the page has none.

extension Notification.Name {
    /// Posted with the tree's scope as its object and `["open": Bool]`: every part of that tree opens or closes.
    static let studioTreeAll = Notification.Name("StudioTreeAll")
}

private struct TreeScopeKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// The tree a section is in, for ⌥⌘→ and ⌥⌘←.
    var treeScope: UUID? {
        get { self[TreeScopeKey.self] }
        set { self[TreeScopeKey.self] = newValue }
    }
}

extension View {
    /// ⌥⌘→ / ⌥⌘← call `all`; ⌥→ / ⌥← call `selected`, which says whether it did anything.
    func treeKeys(all: @escaping (Bool) -> Void, selected: ((Bool) -> Bool)? = nil) -> some View {
        onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            let open = press.key == .rightArrow
            if press.modifiers.contains(.command), press.modifiers.contains(.option) {
                all(open)
                return .handled
            }
            if press.modifiers.intersection([.shift, .control, .option, .command]) == .option, let selected, selected(open) { return .handled }
            return .ignored
        }
    }

    /// A tree whose sections open and close together with ⌥⌘→ and ⌥⌘←: what is inside gets the scope, and
    /// `foldsWithTree` there follows the keys.
    func treeScoped(_ scope: UUID) -> some View {
        environment(\.treeScope, scope)
            .treeKeys(all: { open in NotificationCenter.default.post(name: .studioTreeAll, object: scope, userInfo: ["open": open]) })
    }

    /// Runs `change` when the tree this is in is opened or closed whole.
    func onTreeAll(_ change: @escaping (Bool) -> Void) -> some View {
        modifier(TreeAllWatcher(change: change))
    }

    /// A section's header that folds with its tree's ⌥⌘← and opens with ⌥⌘→.
    func foldsWithTree(_ expanded: Binding<Bool>) -> some View {
        onTreeAll { open in withAnimation(.snappy) { expanded.wrappedValue = open } }
    }

    /// Marks the list ⌘⇧E puts the keys in: a page's navigator, or (`sidebar`) the window's sidebar.
    func navigatorFocusTarget(sidebar: Bool = false, command: ((UInt16) -> Bool)? = nil) -> some View {
        background(NavigatorFocusProbe(isSidebar: sidebar, command: command))
    }
}

private struct TreeAllWatcher: ViewModifier {
    @Environment(\.treeScope) private var scope
    let change: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .studioTreeAll)) { note in
            guard let scope, note.object as? UUID == scope, let open = note.userInfo?["open"] as? Bool else { return }
            change(open)
        }
    }
}

// MARK: Focus the navigator

/// A view behind a list, finding the list's table in the window when ⌘⇧E asks for it.
private struct NavigatorFocusProbe: NSViewRepresentable {
    let isSidebar: Bool
    let command: ((UInt16) -> Bool)?

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isSidebar = isSidebar
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.isSidebar = isSidebar
        view.command = command
    }

    final class ProbeView: NSView {
        var isSidebar = false
        var command: ((UInt16) -> Bool)? {
            didSet { if (oldValue == nil) != (command == nil) { updateMonitor() } }
        }
        private var monitor: Any?

        private func updateMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil, command != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
                      [8, 9, 51].contains(event.keyCode) else { return event }
                let number = event.windowNumber
                let key = event.keyCode
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.windowNumber == number,
                          self.isShown, let table = self.table, window.firstResponder === table else { return false }
                    return self.command?(key) == true
                }
                return handled ? nil : event
            }
        }
        nonisolated(unsafe) private static var probes = NSHashTable<ProbeView>.weakObjects()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateMonitor()
            if window != nil { Self.probes.add(self) } else { Self.probes.remove(self) }
        }

        /// The table under this view: the list it stands behind.
        private var table: NSTableView? {
            guard let window, let content = window.contentView else { return nil }
            let area = convert(bounds, to: nil)
            func find(_ view: NSView) -> NSTableView? {
                if let table = view as? NSTableView, !table.isHiddenOrHasHiddenAncestor,
                   table.enclosingScrollView.map({ $0.convert($0.bounds, to: nil).intersects(area) }) ?? false {
                    return table
                }
                for child in view.subviews { if let found = find(child) { return found } }
                return nil
            }
            return find(content)
        }

        private var isShown: Bool { window != nil && !isHiddenOrHasHiddenAncestor && visibleRect.width > 20 && visibleRect.height > 20 }

        /// Puts the keys in the key window's navigator, else its sidebar; a row is chosen when none is.
        @MainActor
        static func focus() {
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.orderedWindows.first else { return }
            let here = probes.allObjects.filter { $0.window === window && $0.isShown }
            guard let probe = here.first(where: { !$0.isSidebar && $0.table?.window?.firstResponder !== $0.table }) ?? here.first(where: \.isSidebar),
                  let table = probe.table else { return }
            window.makeFirstResponder(table)
            if table.selectedRow < 0, table.numberOfRows > 0 {
                let first = (0..<table.numberOfRows).first { table.delegate?.tableView?(table, shouldSelectRow: $0) ?? true } ?? 0
                table.selectRowIndexes([first], byExtendingSelection: false)
            }
        }
    }
}

/// View → Focus the Navigator (⌘⇧E): the arrow keys go to the page's tree — the code's files, the connections, the
/// clusters, the branches — or, pressed again there or on a page without one, to the sidebar.
struct TreeCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button("Focus the Navigator") { NavigatorFocusProbe.ProbeView.focus() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
        }
    }
}
