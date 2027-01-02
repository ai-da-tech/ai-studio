import AppKit
import Environments
import Foundation
import Observation
import WebKit

/// The page of the preview panel beside a conversation: the user's own look at what the agent builds, and the
/// elements they point at for it. Like the agent's browser it keeps no cookies of the user's, and for a project
/// elsewhere `localhost` is the host's, through the same tunnel; it opens the web alone, never this Mac's files,
/// and the page's scripts can't reach AI Studio — only the picker, in a world of its own, talks to it.
@MainActor @Observable
public final class PreviewPage: NSObject {
    /// The page's address as the user knows it: the host's `localhost` is shown as `localhost`.
    public private(set) var url: URL?
    public private(set) var title = ""
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    public private(set) var isLoading = false
    /// Why the last page didn't load.
    public private(set) var failure: String?
    /// The web view, once made: for a project elsewhere only after its tunnel is up.
    public private(set) var webView: WKWebView?
    /// Whether a click on the page picks the element under it.
    public var isPicking = false {
        didSet { if isPicking != oldValue { Task { await arm() } } }
    }
    /// What a pick gives: the element and, when it could be drawn, a PNG of it.
    @ObservationIgnored public var picked: ((ElementPick, Data?) -> Void)?

    @ObservationIgnored private let host: (any ProjectHost)?
    @ObservationIgnored private var tunnel: BrowserTunnel?
    @ObservationIgnored private var preparing: Task<WKWebView, any Error>?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    /// A page for a project on `host`; nil `host` is this Mac.
    public init(host: (any ProjectHost)?) {
        self.host = host
    }

    // MARK: - Going places

    /// Opens what was typed, or a link: `localhost:3000` is taken as http.
    public func open(_ address: String) async {
        guard let typed = PreviewLinks.address(address) else {
            failure = String(localized: "The preview opens web addresses only.")
            return
        }
        await open(typed)
    }

    public func open(_ address: URL) async {
        guard PreviewLinks.allowsNavigation(to: address, mainFrame: true) else {
            failure = String(localized: "The preview opens web addresses only.")
            return
        }
        // A project elsewhere first opens its tunnel, which takes a moment.
        isLoading = true
        do {
            let webView = try await prepare()
            failure = nil
            url = address
            webView.load(URLRequest(url: PreviewLinks.loaded(address, throughTunnel: tunnel != nil)))
        } catch {
            isLoading = false
            failure = error.localizedDescription
        }
    }

    public func back() { webView?.goBack() }
    public func forward() { webView?.goForward() }

    public func reload() {
        guard let webView else { return }
        failure = nil
        if webView.url == nil, let url { webView.load(URLRequest(url: PreviewLinks.loaded(url, throughTunnel: tunnel != nil))) } else { webView.reload() }
    }

    public func stopLoading() { webView?.stopLoading() }

    /// Drops the page and the tunnel; the next `open` starts afresh.
    public func close() {
        isPicking = false
        observations = []
        webView?.stopLoading()
        webView = nil
        preparing = nil
        tunnel?.proxy.stop()
        tunnel = nil
        url = nil
        title = ""
        failure = nil
    }

    // MARK: - The web view

    private func prepare() async throws -> WKWebView {
        if let webView { return webView }
        if let preparing { return try await preparing.value }
        let task = Task { @MainActor [host] in
            let configuration = WKWebViewConfiguration()
            configuration.enableInspectorIfAvailable()
            let store = WKWebsiteDataStore.nonPersistent()
            let tunnel = try await BrowserTunnel.start(for: host, store: store)
            configuration.websiteDataStore = store
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            configuration.userContentController.addUserScript(PickerScript.userScript)
            configuration.userContentController.add(PickerHandler(page: self), contentWorld: PickerScript.world, name: PickerScript.handler)
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            view.navigationDelegate = self
            view.uiDelegate = self
            view.allowsBackForwardNavigationGestures = true
            view.isInspectable = true
            self.tunnel = tunnel
            self.watch(view)
            self.webView = view
            return view
        }
        preparing = task
        defer { preparing = nil }
        return try await task.value
    }

    private func watch(_ view: WKWebView) {
        // KVO from WebKit comes on the main thread.
        let changed: @Sendable (WKWebView) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        observations = [
            view.observe(\.url) { view, _ in changed(view) },
            view.observe(\.title) { view, _ in changed(view) },
            view.observe(\.canGoBack) { view, _ in changed(view) },
            view.observe(\.canGoForward) { view, _ in changed(view) },
            view.observe(\.isLoading) { view, _ in changed(view) },
        ]
    }

    private func sync() {
        guard let webView else { return }
        if let current = webView.url { url = PreviewLinks.shown(current) }
        title = webView.title ?? ""
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
    }

    // MARK: - Picking

    /// Turns the page's picker on or off as `isPicking` says.
    private func arm() async {
        guard let webView else {
            isPicking = false
            return
        }
        let call = isPicking ? "window.__aiStudioPicker && window.__aiStudioPicker.start()" : "window.__aiStudioPicker && window.__aiStudioPicker.stop()"
        _ = try? await webView.callAsyncJavaScript(call, arguments: [:], in: nil, contentWorld: PickerScript.world)
        if isPicking { webView.window?.makeFirstResponder(webView) }
    }

    fileprivate func received(_ body: Any, fromMainFrame: Bool) {
        guard fromMainFrame, let fields = body as? [String: Any] else { return }
        switch fields["type"] as? String {
        case "cancel":
            isPicking = false
        case "pick":
            guard isPicking, let pick = ElementPick(message: fields) else { return }
            isPicking = false
            Task { picked?(pick, await snapshot(of: pick.rect)) }
        default:
            break
        }
    }

    /// A PNG of the part of the page at `rect`, as much of it as shows.
    private func snapshot(of rect: CGRect) async -> Data? {
        guard let webView else { return nil }
        let visible = rect.intersection(CGRect(origin: .zero, size: webView.bounds.size))
        guard !visible.isNull, visible.width >= 2, visible.height >= 2 else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = visible
        guard let image = try? await webView.takeSnapshot(configuration: configuration), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        return png
    }
}

// MARK: - WebKit

extension PreviewPage: WKNavigationDelegate, WKUIDelegate {
    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let target = action.request.url else { return .cancel }
        let mainFrame = action.targetFrame?.isMainFrame ?? true
        if PreviewLinks.allowsNavigation(to: target, mainFrame: mainFrame) { return .allow }
        // A mail link goes to the mail app when the user clicked it; files and the rest stay shut.
        if action.navigationType == .linkActivated, target.scheme?.lowercased() == "mailto" { NSWorkspace.shared.open(target) }
        return .cancel
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        failure = nil
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        sync()
        // A new document has a picker of its own, off until told.
        if isPicking { Task { await arm() } }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        record(error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        record(error)
    }

    private func record(_ error: any Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        // A navigation the panel itself refused.
        if error.domain == WKError.errorDomain, error.code == 102 { return }
        failure = error.localizedDescription
        sync()
    }

    public func webView(
        _ webView: WKWebView,
        respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        BrowserTunnel.answer(challenge, authority: tunnel?.authority)
    }

    /// A link to a new window opens here: the panel has one page.
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let target = navigationAction.request.url,
           PreviewLinks.allowsNavigation(to: target, mainFrame: true) {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

/// Hands the picker's messages to the page without the web view keeping the page alive.
private final class PickerHandler: NSObject, WKScriptMessageHandler {
    private weak var page: PreviewPage?

    @MainActor init(page: PreviewPage) {
        self.page = page
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard message.world == PickerScript.world else { return }
            page?.received(message.body, fromMainFrame: message.frameInfo.isMainFrame)
        }
    }
}

// isInspectable permits remote inspection. Local Web Inspector also needs WebKit's
// developer extras preference, which isn't exposed on every macOS release.
extension WKWebViewConfiguration {
    func enableInspectorIfAvailable() {
        if preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            preferences.setValue(true, forKey: "developerExtrasEnabled")
        }
    }
}
