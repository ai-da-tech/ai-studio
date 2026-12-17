import AppKit
import SwiftUI

/// Leave the split and its collapse button to AppKit. While dragging the sidebar divider,
/// move just a guide so long conversations and diffs only reflow once, on release.
struct SidebarDivider: NSViewRepresentable {
    let collapse: () -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.collapse = collapse }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var collapse: (() -> Void)?
        private var monitor: Any?
        private weak var divider: NSSplitView?
        private var start: CGFloat = 0
        private var offset: CGFloat = 0
        private var guide: NSView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(cancelDrag),
                name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioDemo") && UserDefaults.standard.bool(forKey: "StudioTestDivider") {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(4))
                    await self?.exercise()
                }
            }
            #endif
        }

        func stop() {
            cancelDrag()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        }

        @objc private func cancelDrag() {
            guide?.removeFromSuperview()
            guide = nil
            divider = nil
        }

        private var split: NSSplitView? {
            var parent = superview
            while let view = parent {
                if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2,
                   isDescendant(of: split.arrangedSubviews[0]) { return split }
                parent = view.superview
            }
            return nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            if event.type == .leftMouseDown {
                cancelDrag()
                guard event.clickCount == 1, !isHiddenOrHasHiddenAncestor,
                      let split, let first = split.arrangedSubviews.first, !split.isSubviewCollapsed(first) else { return false }
                let point = split.convert(event.locationInWindow, from: nil)
                let edge = first.frame.maxX
                guard abs(point.x - edge) <= 4, split.bounds.contains(point),
                      window.contentLayoutRect.contains(event.locationInWindow) else { return false }
                divider = split
                start = edge
                offset = point.x - edge
                return true
            }
            guard let divider else { return false }
            if event.type == .keyDown {
                guard event.keyCode == 53 else { return false }
                cancelDrag()
                return true
            }
            let x = divider.convert(event.locationInWindow, from: nil).x - offset
            let closing = x < 110
            let target = closing ? 0 : min(340, divider.maxPossiblePositionOfDivider(at: 0), max(220, x))
            if event.type == .leftMouseUp {
                let moved = guide != nil
                cancelDrag()
                guard moved else { return true }
                if closing { collapse?() }
                else if abs(target - start) >= 1 { divider.setPosition(target, ofDividerAt: 0) }
                return true
            }
            guard guide != nil || abs(x - start) >= 2 else { return true }
            guard let host = window.contentView else { return true }
            let line = guide ?? NSView()
            if guide == nil {
                line.wantsLayer = true
                line.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                host.addSubview(line, positioned: .above, relativeTo: nil)
                guide = line
            }
            let rect = divider.convert(divider.bounds, to: host)
            line.frame = NSRect(x: rect.minX + max(1, target) - 1, y: rect.minY, width: 2, height: rect.height)
            return true
        }

        #if DEBUG
        private func exercise() async {
            guard let window, let split else { soakReport("missing split"); return }
            let x = split.arrangedSubviews[0].frame.maxX
            let target: CGFloat = x < 280 ? 320 : 230
            func send(_ type: NSEvent.EventType, _ width: CGFloat) -> Bool {
                let point = split.convert(NSPoint(x: width, y: split.bounds.midY), to: nil)
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return false }
                NSApp.sendEvent(event)
                return type == .leftMouseUp || divider != nil
            }
            guard send(.leftMouseDown, x) else { soakReport("missed divider"); return }
            for i in 1...120 { _ = send(.leftMouseDragged, x + (target - x) * CGFloat(i) / 120) }
            let stable = split.arrangedSubviews[0].frame.maxX == x && guide != nil
            _ = send(.leftMouseUp, target)
            window.layoutIfNeeded()
            let end = split.arrangedSubviews[0].frame.maxX
            guard send(.leftMouseDown, end), send(.leftMouseDragged, 60),
                  let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                      windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { soakReport("missing drag"); return }
            NSApp.sendEvent(escape)
            let cancelled = guide == nil && divider == nil && split.arrangedSubviews[0].frame.maxX == end
            guard send(.leftMouseDown, end), send(.leftMouseDragged, 60) else { soakReport("missing collapse"); return }
            _ = send(.leftMouseUp, 60)
            try? await Task.sleep(for: .seconds(1))
            let folded = split.arrangedSubviews.first.map { split.isSubviewCollapsed($0) || $0.frame.width < 1 } ?? false
            soakReport("stable=\(stable) start=\(x) target=\(target) end=\(end) cancelled=\(cancelled) folded=\(folded)")
        }
        #endif
    }
}
