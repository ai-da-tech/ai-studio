import SwiftUI
import WebKit

/// Keep WebKit and its inspector siblings together when moving between windows.
@MainActor
final class BrowserSurface: NSView {
    let webView: WKWebView
    private var openedInspector = false

    init(_ view: WKWebView, fixedViewport: Bool) {
        webView = view
        super.init(frame: view.bounds)
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        if fixedViewport {
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(checkViewport),
                name: NSView.frameDidChangeNotification, object: view)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !openedInspector else { return }
        Task { @MainActor [weak self] in
            guard let self, window != nil, !openedInspector else { return }
            inspect("show")
        }
    }

    // An attached inspector would change browser_resize and the agent's screenshots.
    @objc private func checkViewport() {
        guard webView.frame.size != bounds.size else { return }
        Task { @MainActor [weak self] in
            guard let self, webView.frame.size != bounds.size else { return }
            inspect("detach")
        }
    }

    @discardableResult
    func inspect(_ action: String) -> Bool {
        let getter = NSSelectorFromString("_inspector")
        let command = NSSelectorFromString(action)
        guard webView.responds(to: getter),
              let inspector = webView.perform(getter)?.takeUnretainedValue() as? NSObject,
              inspector.responds(to: command) else { return false }
        _ = inspector.perform(command)
        if action == "show" { openedInspector = true }
        if action == "close" { openedInspector = false }
        return true
    }
}

struct BrowserHost: NSViewRepresentable {
    let surface: BrowserSurface
    var ownsSurface: @MainActor () -> Bool = { true }

    final class Container: NSView {
        override func layout() {
            super.layout()
            // SwiftUI measures a new host at zero before placing it. Shrinking a
            // docked inspector to zero corrupts WebKit's split on reattachment.
            guard !bounds.isEmpty else { return }
            subviews.first?.frame = bounds
        }
    }

    func makeNSView(context: Context) -> Container { Container() }

    func updateNSView(_ container: Container, context: Context) {
        // The outgoing split pane can still update while its replacement is visible.
        guard ownsSurface(), surface.superview !== container else { return }
        container.subviews = []
        surface.removeFromSuperview()
        container.addSubview(surface)
        container.needsLayout = true
    }
}
