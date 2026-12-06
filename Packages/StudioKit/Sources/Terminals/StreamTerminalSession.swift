import AppKit
import Observation
import SwiftTerm

/// A terminal whose program runs elsewhere — a shell in a Kubernetes pod — joined by a stream: what is typed goes
/// to `write`, the size to `resize`, and what the program prints comes in through `receive`.
@MainActor
@Observable
public final class StreamTerminalSession: Identifiable {
    public let id = UUID()
    public let name: String
    /// Why it ended, once it has.
    public private(set) var ended: String?
    public private(set) var title: String?

    @ObservationIgnored public private(set) lazy var view: TerminalView = makeView()
    @ObservationIgnored private var relay: Relay?
    private let write: @Sendable (Data) async -> Void
    private let resize: @Sendable (Int, Int) async -> Void

    public init(name: String, write: @escaping @Sendable (Data) async -> Void, resize: @escaping @Sendable (Int, Int) async -> Void) {
        self.name = name
        self.write = write
        self.resize = resize
    }

    public func receive(_ data: Data) {
        view.feed(byteArray: ArraySlice([UInt8](data)))
    }

    public func end(_ reason: String) {
        guard ended == nil else { return }
        ended = reason
        view.feed(text: "\r\n\u{1B}[2m[" + reason + "]\u{1B}[0m\r\n")
    }

    private func makeView() -> TerminalView {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.optionAsMetaKey = false
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        view.nativeBackgroundColor = dark ? NSColor(srgbRed: 0.118, green: 0.122, blue: 0.133, alpha: 1) : NSColor(srgbRed: 0.985, green: 0.985, blue: 0.99, alpha: 1)
        view.nativeForegroundColor = dark ? NSColor(white: 0.88, alpha: 1) : NSColor(white: 0.13, alpha: 1)
        let relay = Relay(session: self)
        self.relay = relay
        view.terminalDelegate = relay
        return view
    }

    fileprivate func typed(_ data: Data) {
        guard ended == nil else { return }
        let write = write
        Task { await write(data) }
    }

    fileprivate func sized(_ columns: Int, _ rows: Int) {
        let resize = resize
        Task { await resize(columns, rows) }
    }

    fileprivate func titled(_ title: String) { self.title = title }

    /// SwiftTerm's callbacks, on the main thread.
    private final class Relay: TerminalViewDelegate {
        weak var session: StreamTerminalSession?
        init(session: StreamTerminalSession) { self.session = session }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            MainActor.assumeIsolated { session?.typed(Data(data)) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated { session?.sized(newCols, newRows) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            MainActor.assumeIsolated { session?.titled(title) }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) { NSWorkspace.shared.open(url) }
        }
        func bell(source: TerminalView) { NSSound.beep() }
        func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
