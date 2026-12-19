import AppKit
import SwiftUI

public enum CompletionPreferences {
    public static let delay = "Editor.CompletionDelay"
    public static let limit = "Editor.CompletionLimit"
    public static let accept = "Editor.CompletionAccept"
    public static let words = "Editor.CompletionWords"

    static func value(_ key: String, default fallback: Int, in bounds: ClosedRange<Int>) -> Int {
        let n = UserDefaults.standard.object(forKey: key) as? Int ?? fallback
        return min(bounds.upperBound, max(bounds.lowerBound, n))
    }
}

/// A nonactivating child keeps keyboard focus in the editor while local and server results arrive.
@MainActor
final class CompletionPanel {
    private let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private var monitor: Any?
    private var observer: NSObjectProtocol?
    private var entries: [EditorCompletion] = []
    private var selected = 0
    private var explicit = false
    private var prefix = ""
    private var point = NSRect.zero
    var choose: (EditorCompletion) -> Void = { _ in }
    var highlight: (EditorCompletion) -> Void = { _ in }
    var dismiss: () -> Void = {}
    private lazy var host = NSHostingView(rootView: AnyView(EmptyView()))

    func present(_ items: [EditorCompletion], prefix: String, at rect: NSRect, parent: NSWindow) {
        let previous = explicit && entries.indices.contains(selected) ? entries[selected] : nil
        entries = items
        let index = previous.flatMap { old in
            items.firstIndex { $0 == old && $0.labelDetail == old.labelDetail }
                ?? items.firstIndex { $0.label == old.label && $0.insert == old.insert && $0.detail == old.detail && $0.labelDetail == old.labelDetail }
        }
        explicit = index != nil
        selected = index ?? 0
        self.prefix = prefix
        point = rect
        if window.parent !== parent {
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = true
            window.contentView = host
            parent.addChildWindow(window, ordered: .above)
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
            }
        }
        render()
        window.orderFront(nil)
    }

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        monitor = nil
        observer = nil
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
        entries = []
        explicit = false
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard !entries.isEmpty else { return false }
        if event.window === window { return false }
        guard event.type == .keyDown, event.window === window.parent,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            dismiss()
            return false
        }
        switch event.keyCode {
        case 125, 126:
            selected = (selected + (event.keyCode == 125 ? 1 : entries.count - 1)) % entries.count
            explicit = true
            render()
        case 53: dismiss()
        case 36, 76, 48:
            let mode = UserDefaults.standard.string(forKey: CompletionPreferences.accept)
            if (event.keyCode == 48 ? mode == "enter" : mode == "tab") || event.modifierFlags.contains(.shift) {
                dismiss()
                return false
            }
            choose(entries[selected])
        default:
            if [123, 124, 115, 119, 116, 121].contains(event.keyCode) { dismiss() }
            return false
        }
        return true
    }

    private func render() {
        guard let screen = window.parent?.screen?.visibleFrame, entries.indices.contains(selected) else { return }
        highlight(entries[selected])
        let width = min(screen.width, 420)
        let rowHeight: CGFloat = 25
        let height = CGFloat(min(8, entries.count)) * rowHeight + 10
        let item = EditorLanguage.Suggestion(completion: entries[selected])
        let docs = [item.sourcePreview ?? item.completion.labelDetail ?? item.completion.detail, item.documentation]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        let x = max(screen.minX, min(point.minX - 20, screen.maxX - width))
        let side = !docs.isEmpty && (x + width + 306 <= screen.maxX || x - 306 >= screen.minX)
        let left = side && x + width + 306 > screen.maxX
        let below = !side && !docs.isEmpty
        let size = NSSize(width: width + (side ? 306 : 0), height: side ? max(height, 130) : height + (below ? 106 : 0))
        let y = point.minY - size.height >= screen.minY ? point.minY - size.height : point.maxY
        window.setFrame(NSRect(origin: NSPoint(x: x - (left ? 306 : 0), y: min(screen.maxY - size.height, y)), size: size), display: false)
        let select = choose
        let rows = entries
        let active = selected
        let query = prefix
        let detail = ScrollView {
            Text(verbatim: docs).font(.system(size: 12, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }.frame(width: below ? width : 300, height: below ? 100 : size.height).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        host.rootView = AnyView(HStack(alignment: .top, spacing: 6) {
            if left { detail }
            VStack(spacing: 6) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows.indices, id: \.self) { i in
                                let suggestion = EditorLanguage.Suggestion(completion: rows[i])
                                Button { select(rows[i]) } label: {
                                    HStack(spacing: 6) {
                                        suggestion.image.foregroundStyle(suggestion.imageColor).frame(width: 17)
                                        Text(Self.marked(rows[i].label, query)).strikethrough(rows[i].deprecated).layoutPriority(1)
                                        Spacer(minLength: 0)
                                        if let text = suggestion.detail { Text(verbatim: text).font(.caption).foregroundStyle(.secondary) }
                                    }.font(.system(size: 12, design: .monospaced)).lineLimit(1)
                                        .padding(.horizontal, 6).frame(height: rowHeight).contentShape(Rectangle())
                                        .background(i == active ? Color(nsColor: SuggestionHighlight.color) : .clear, in: RoundedRectangle(cornerRadius: 5))
                                }.buttonStyle(.plain).id(i)
                            }
                        }
                    }.onChange(of: active, initial: true) { proxy.scrollTo(active) }
                }.padding(5).frame(width: width, height: height).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                if below { detail }
            }
            if side && !left { detail }
        }.frame(width: size.width, height: size.height, alignment: .top))
    }

    private static func marked(_ label: String, _ query: String) -> AttributedString {
        var result = AttributedString(label)
        var start = result.startIndex
        for c in query {
            guard let match = result[start...].range(of: String(c), options: .caseInsensitive) else { break }
            result[match].foregroundColor = Color(nsColor: .systemTeal)
            start = match.upperBound
        }
        return result
    }
}
