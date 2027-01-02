import AppKit
import Environments
import Foundation
import Network
import Synchronization
import UniformTypeIdentifiers
import WebKit

/// The address of the page a browser shows now, readable off the main actor: the permission gate asks it whether an
/// action on the page reaches this Mac's own servers or someone else's.
public final class BrowserLocation: Sendable {
    private let url = Mutex<URL?>(nil)

    public init() {}

    public var current: URL? { url.withLock { $0 } }

    func set(_ value: URL?) { url.withLock { $0 = value } }

    /// Whether `url` is a server on the project's own machine — this Mac, or the host or sandbox the project lives
    /// on, which the browser reaches through its tunnel.
    public static func isLocal(_ url: URL?) -> Bool {
        guard let url else { return true }
        if ["about", "file", "data"].contains(url.scheme?.lowercased() ?? "") { return true }
        guard let host = url.host()?.lowercased() else { return true }
        return host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "::1"
            || host == "[::1]" || host == "0.0.0.0" || host.hasSuffix(".local") || host == "host.docker.internal"
    }
}

/// The way a browser of a project that lives elsewhere reaches its host: a proxy on this Mac's loopback whose
/// connections go out through the host's tunnel, and the certificate authority of the host's own HTTPS proxy.
struct BrowserTunnel {
    let proxy: BrowserProxy
    let authority: SecCertificate?

    /// Starts the tunnel for `host` and points `store` at it; nil for a project on this Mac.
    @MainActor static func start(for host: (any ProjectHost)?, store: WKWebsiteDataStore) async throws -> BrowserTunnel? {
        guard let host, let proxy = BrowserProxy(host: host) else { return nil }
        let exit = try? await host.run(BrowserPage.exitCommand, in: "/", timeout: .seconds(20))
        let lines = (exit?.output ?? "").components(separatedBy: "\n")
        proxy.upstream = lines.first.flatMap(BrowserProxy.proxyAddress)
        let authority = lines.count > 1 ? BrowserPage.certificate(base64PEM: lines[1]) : nil
        let port = try await proxy.start()
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            proxy.stop()
            throw BrowserFailure("The browser's proxy has no port.")
        }
        store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: endpointPort))]
        return BrowserTunnel(proxy: proxy, authority: authority)
    }

    /// Pages through a sandbox's proxy come signed by its authority: it is trusted for them, nothing else is changed.
    static func answer(
        _ challenge: URLAuthenticationChallenge,
        authority: SecCertificate?
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let authority,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        SecTrustSetAnchorCertificates(trust, [authority] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, false)
        guard SecTrustEvaluateWithError(trust, nil) else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}

/// One browser window an agent drives for a project: a WebKit page of its own, without the user's cookies, that
/// reaches the web the way the project's commands do — from this Mac for a local project, through the host's
/// tunnel for one on a server, in a sandbox or in a container — shown so the user watches what the agent does.
@MainActor
public final class BrowserPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    public let name: String
    public let location = BrowserLocation()
    private let host: (any ProjectHost)?
    private var proxy: BrowserProxy?
    private var webView: WKWebView?
    private var window: NSWindow?
    /// Studio hosts the agent's isolated page in its project panel. Standalone clients use a window.
    public var present: (@MainActor (WKWebView?, CGSize?) -> Void)?
    private var failure: String?
    /// The certificate authority of the host's proxy, which reads HTTPS to apply a sandbox's rules: trusted in this
    /// window alone.
    private var proxyAuthority: SecCertificate?
    private var dialogs: [String] = []
    /// The status of the page's own response when it was an error, such as a sandbox's 403 for a blocked site.
    private var errorStatus: Int?

    /// The project's folders on its host, against which a file's relative path is looked up.
    private let folders: [String]
    /// Serves the project's files — an HTML page and what it loads — read through its host.
    private let files: ProjectFiles

    /// A browser for the project called `name` on `host`; nil `host` is this Mac.
    public init(name: String, host: (any ProjectHost)?, folders: [String] = []) {
        self.name = name
        self.host = host
        self.folders = folders
        files = ProjectFiles(host: host)
    }

    /// The folder screenshots go to.
    public static var screenshots: URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/Browser", directoryHint: .isDirectory)
    }

    /// The page's web view, made on first use with the proxy its host needs, its window shown without taking focus.
    private func view() async throws -> WKWebView {
        if let webView {
            if window?.isVisible == false { window?.orderFront(nil) }
            return webView
        }
        let configuration = WKWebViewConfiguration()
        configuration.enableInspectorIfAvailable()
        let store = WKWebsiteDataStore.nonPersistent()
        if let tunnel = try await BrowserTunnel.start(for: host, store: store) {
            proxy = tunnel.proxy
            proxyAuthority = tunnel.authority
        }
        configuration.websiteDataStore = store
        configuration.setURLSchemeHandler(files, forURLScheme: ProjectFiles.scheme)
        configuration.userContentController.addUserScript(
            WKUserScript(source: PageScripts.consoleRecorder, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // Kept running behind other windows: a page there counts as hidden to WebKit, which then stops animation
        // frames, and pages that draw by them — Flutter's — never draw at all (2026-12-15, a Flutter app's login
        // page never showed to an agent). The window is the agent's, watched or not.
        configuration.preferences.inactiveSchedulingPolicy = .none
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
        if webView.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
            webView.setValue(false, forKey: "windowOcclusionDetectionEnabled")
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isInspectable = true
        if let present {
            self.webView = webView
            present(webView, webView.frame.size)
            return webView
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = String(localized: "Browser — \(name)")
        window.contentView = webView
        window.center()
        window.orderFront(nil)
        self.webView = webView
        self.window = window
        return webView
    }

    /// Closes the window and the proxy.
    public func close() {
        present?(nil, nil)
        window?.close()
        window = nil
        webView = nil
        proxy?.stop()
        proxy = nil
        location.set(nil)
    }

    // MARK: - What the agent does

    /// Opens `url` and waits for it to load; `localhost:3000` without a scheme is taken as http. On a project
    /// elsewhere `localhost` becomes `project.localhost`, which goes to the host's own servers through the tunnel.
    public func open(_ address: String) async throws -> String {
        let webView = try await view()
        present?(webView, nil)
        var url: URL
        if let path = Self.filePath(address) {
            // A file of the project — an HTML page an agent writes — read through the host, with what it loads.
            guard let file = await resolve(path) else {
                throw BrowserFailure("No file \(path)\(folders.isEmpty ? "" : " in the project (\(folders.joined(separator: ", ")))"). Give its absolute path.")
            }
            guard let served = ProjectFiles.url(of: file) else { throw BrowserFailure("Not a file path: \(path).") }
            url = served
        } else {
            guard let address = Self.url(address) else { throw BrowserFailure("Not an address: \(address).") }
            url = address
            if proxy != nil { url = Self.throughTunnel(url) }
        }
        failure = nil
        webView.load(URLRequest(url: url))
        do {
            try await settle(webView)
        } catch let error as BrowserFailure where proxy?.upstream != nil && !BrowserLocation.isLocal(url) {
            throw BrowserFailure(error.message + " The project's sandbox lets the page out only where its network rules allow; the user can allow \(url.host() ?? "the site") in the sandbox's network settings.")
        }
        var text = try await summary(webView)
        if errorStatus == 403, proxy?.upstream != nil, !BrowserLocation.isLocal(url) {
            text += "\nThe project's sandbox may block \(url.host() ?? "the site") by its network rules; the user can allow it in the sandbox's network settings."
        }
        if url.host() == Self.tunnelHost {
            text += "\n(project.localhost is localhost on the project's host; a page asking for localhost by its full address reaches this Mac instead.)"
        }
        return text
    }

    nonisolated static let tunnelHost = "project.localhost"

    /// A loopback address made one that goes through the proxy.
    nonisolated static func throughTunnel(_ url: URL) -> URL {
        guard let host = url.host(), BrowserProxy.isLoopback(host), !host.hasSuffix(".localhost"),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.host = tunnelHost
        return parts.url ?? url
    }

    /// Prints the host's HTTPS proxy and its certificate authority, a line each.
    nonisolated static let exitCommand = #"printf '%s\n%s\n' "${HTTPS_PROXY:-${https_proxy:-}}" "${PROXY_CA_CERT_B64:-}""#

    nonisolated static func certificate(base64PEM: String) -> SecCertificate? {
        guard let pem = Data(base64Encoded: base64PEM.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let text = String(decoding: pem, as: UTF8.self)
        let body = text.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    public func back() async throws -> String {
        let webView = try await view()
        guard webView.canGoBack else { throw BrowserFailure("There is no page to go back to.") }
        failure = nil
        webView.goBack()
        try await settle(webView)
        return try await summary(webView)
    }

    public func reload() async throws -> String {
        let webView = try await view()
        failure = nil
        webView.reload()
        try await settle(webView)
        return try await summary(webView)
    }

    /// The page's outline with numbered controls.
    public func snapshot(limit: Int = 20_000) async throws -> String {
        let webView = try await view()
        try opened(webView)
        try await readable(webView)
        let outline = try await run(PageScripts.snapshot(limit: limit), in: webView)
        return try await summary(webView) + "\n\n" + outline
    }

    /// Runs one of the actions on a numbered control, then waits for what it started and tells what the page is now.
    public func act(_ script: String) async throws -> String {
        let webView = try await view()
        let before = webView.url
        failure = nil
        let result = try await run(script, in: webView)
        if result.hasPrefix("error: ") { throw BrowserFailure(String(result.dropFirst(7))) }
        try await Task.sleep(for: .milliseconds(300))
        try await settle(webView)
        var text = result
        if webView.url != before { text += "; the page is now \(webView.url?.absoluteString ?? "blank")" }
        if !dialogs.isEmpty {
            text += "\nThe page said: " + dialogs.joined(separator: "\n")
            dialogs = []
        }
        return text
    }

    /// Waits up to `seconds` for `text` to show on the page.
    public func wait(for text: String, seconds: Double) async throws -> String {
        let webView = try await view()
        try opened(webView)
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            try await readable(webView)
            if try await webView.evaluateJavaScript(PageScripts.has(text)) as? Bool == true { return "“\(text)” is on the page" }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw BrowserFailure("“\(text)” did not show in \(Int(seconds)) seconds.")
    }

    public func find(_ text: String) async throws -> String {
        let webView = try await view()
        try opened(webView)
        try await readable(webView)
        return try await run(PageScripts.find(text), in: webView)
    }

    /// Nothing open yet: the agent is told to open the page first, not left to read a blank one as a broken page.
    private func opened(_ webView: WKWebView) throws {
        guard webView.url == nil || webView.url?.absoluteString == "about:blank" else { return }
        throw BrowserFailure("Nothing is open in the browser yet. Call browser_open first, with the page's address (localhost:5173) or the HTML file's path.")
    }

    /// A Flutter app's field takes text only once Flutter has taken its focus, a moment after: typed before, the
    /// text is put back as it was.
    public func focusFlutterField(_ ref: Int) async throws {
        let webView = try await view()
        if try await webView.evaluateJavaScript(PageScripts.focusFlutterField(ref)) as? Bool == true {
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// A Flutter web app draws its text on a canvas; its semantics, turned on here, put that text and its controls
    /// in the page for reading and acting on, as a screen reader gets them.
    private func readable(_ webView: WKWebView) async throws {
        if try await webView.evaluateJavaScript(PageScripts.flutterSemantics) as? Bool == true {
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// The console's messages since the last time it was read.
    public func console() async throws -> String {
        let log = try await run(PageScripts.takeConsole, in: try await view())
        return log.isEmpty ? "The console is empty." : log
    }

    /// Runs the agent's own JavaScript, which may `return` a value.
    public func evaluate(_ code: String) async throws -> String {
        let webView = try await view()
        let value = try await webView.callAsyncJavaScript(code, arguments: [:], contentWorld: .page)
        return Self.text(of: value)
    }

    /// Sets the window's page area to `width`×`height` points, for checking a layout at a phone's or a desktop's size.
    public func resize(width: Int, height: Int) async throws -> String {
        let webView = try await view()
        guard (200...4000).contains(width), (200...4000).contains(height) else {
            throw BrowserFailure("Width and height go from 200 to 4000.")
        }
        let size = NSSize(width: width, height: height)
        if let present { present(webView, size) } else { window?.setContentSize(size) }
        return "The page is \(width)×\(height) now."
    }

    /// The widest a screenshot is kept, in pixels: a Retina window's 2419 px came to an agent at full size, about
    /// 2K tokens a picture and 38 pictures in one turn, read again at every later step (2026-12-15).
    nonisolated static let screenshotWidth = 1280

    /// A JPEG of what the page shows, at most `screenshotWidth` wide, saved under `screenshots`; its path.
    public func screenshot(fullPage: Bool) async throws -> URL {
        let webView = try await view()
        let configuration = WKSnapshotConfiguration()
        if fullPage, let height = try await webView.evaluateJavaScript("document.documentElement.scrollHeight") as? Double {
            configuration.rect = NSRect(x: 0, y: 0, width: webView.bounds.width, height: min(height, 16_000))
        }
        let image = try await webView.takeSnapshot(configuration: configuration)
        guard let jpeg = Self.jpeg(image, width: Self.screenshotWidth) else { throw BrowserFailure("The page could not be drawn.") }
        let folder = Self.screenshots
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let file = folder.appending(path: "\(stamp)-\(UUID().uuidString.prefix(4)).jpg")
        try jpeg.write(to: file)
        return file
    }

    /// The picture as a JPEG no wider than `width` pixels, its proportions kept.
    static func jpeg(_ image: NSImage, width: Int) -> Data? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = min(1, Double(width) / Double(source.width))
        let size = (width: max(1, Int((Double(source.width) * scale).rounded())), height: max(1, Int((Double(source.height) * scale).rounded())))
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size.width, pixelsHigh: size.height, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        context.imageInterpolation = .high
        // A page's transparent parts come out white, as a browser shows them.
        context.cgContext.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.cgContext.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        context.cgContext.draw(source, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    // MARK: - Loading

    /// Waits up to 30 seconds for the page to stop loading; a failed load is an error.
    private func settle(_ webView: WKWebView) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        try await Task.sleep(for: .milliseconds(50))
        while webView.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        location.set(webView.url)
        if let failure {
            self.failure = nil
            throw BrowserFailure(failure)
        }
        if webView.isLoading { throw BrowserFailure("The page is still loading after 30 seconds.") }
    }

    private func summary(_ webView: WKWebView) async throws -> String {
        let title = webView.title ?? ""
        let status = errorStatus.map { " (HTTP \($0) \(HTTPURLResponse.localizedString(forStatusCode: $0)))" } ?? ""
        return "\(title.isEmpty ? "Untitled" : title) — \(webView.url?.absoluteString ?? "blank")\(status)"
    }

    private func run(_ script: String, in webView: WKWebView) async throws -> String {
        Self.text(of: try await webView.evaluateJavaScript(script))
    }

    nonisolated static func text(of value: Any?) -> String {
        switch value {
        case nil, is NSNull: return "undefined"
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        default:
            if let value, JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
                return String(decoding: data, as: UTF8.self)
            }
            return String(describing: value!)
        }
    }

    /// An address as typed: a scheme is added when missing — http for this machine's servers, https otherwise.
    /// The file an address names, when it names one: `file://…`, an absolute path, `./` or `../`, or a relative
    /// path to a page (`docs/index.html`, `Retail-WMS/Stock Operations/L126.html`) that isn't a site's address.
    nonisolated static func filePath(_ address: String) -> String? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        if address.hasPrefix("file://") { return URL(string: address)?.path(percentEncoded: false) ?? String(address.dropFirst(7)) }
        if address.contains("://") || address.hasPrefix("about:") || address.hasPrefix("data:") { return nil }
        if address.hasPrefix("/") || address.hasPrefix("./") || address.hasPrefix("../") { return address }
        if address.hasPrefix("~/") { return NSHomeDirectory() + String(address.dropFirst(1)) }
        let path = address.components(separatedBy: CharacterSet(charactersIn: "?#"))[0]
        let first = path.components(separatedBy: "/")[0]
        let page = ["html", "htm", "xhtml", "svg"].contains((path as NSString).pathExtension.lowercased())
        // `example.com/page.html` and `localhost:8080/page.html` are sites; `docs/page.html` is a file.
        guard page, !first.contains(":"), !first.contains(".") || first.contains(" ") || path == first else { return nil }
        return path
    }

    /// A file's path on the host: an absolute one as it is, a relative one in the first project folder that has it.
    private func resolve(_ path: String) async -> String? {
        if path.hasPrefix("/") { return await files.exists(path) ? path : nil }
        for folder in folders {
            let candidate = URL(filePath: folder).appending(path: path).standardizedFileURL.path(percentEncoded: false)
            if await files.exists(candidate) { return candidate }
        }
        return nil
    }

    nonisolated static func url(_ address: String) -> URL? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        if address.contains("://") || address.hasPrefix("about:") || address.hasPrefix("data:") { return URL(string: address) }
        let local = URL(string: "http://\(address)")
        return BrowserLocation.isLocal(local) ? local : URL(string: "https://\(address)")
    }

    // MARK: - WebKit

    /// Pages through a sandbox's proxy come signed by its authority; it is trusted for them, nothing else is changed.
    public func webView(
        _ webView: WKWebView,
        respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        BrowserTunnel.answer(challenge, authority: proxyAuthority)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        record(error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        record(error)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame {
            let status = (navigationResponse.response as? HTTPURLResponse)?.statusCode ?? 200
            errorStatus = status >= 400 ? status : nil
        }
        return .allow
    }

    private func record(_ error: any Error) {
        let error = error as NSError
        // A load replaced by another one is not a failure.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        failure = error.localizedDescription
    }

    /// Links that open a new window open here instead: the agent has one page.
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    // Alerts and confirms don't stop the page: they are answered yes and told to the agent with the action's result.
    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        dialogs.append("alert: \(message)")
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        dialogs.append("confirm (answered OK): \(message)")
        return true
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        dialogs.append("prompt (answered with its default): \(prompt)")
        return defaultText
    }
}

/// The project's files for the browser, at `studio-file://project/<path>`: read through its host, so a page in a
/// sandbox or on an SSH host opens as one on this Mac, and what it loads by relative paths comes the same way.
@MainActor final class ProjectFiles: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "studio-file"
    private let host: (any ProjectHost)?
    private var running: Set<ObjectIdentifier> = []

    init(host: (any ProjectHost)?) { self.host = host }

    nonisolated static func url(of path: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "project"
        components.path = path
        return components.url
    }

    func read(_ path: String) async -> Data? {
        if let host { return try? await host.read(path) }
        return FileManager.default.contents(atPath: path)
    }

    func exists(_ path: String) async -> Bool {
        if let host { return (try? await host.run("test -f '" + path.replacingOccurrences(of: "'", with: "'\\''") + "'", in: "/", timeout: .seconds(20)))?.status == 0 }
        return FileManager.default.fileExists(atPath: path)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        running.insert(id)
        guard let url = task.request.url else {
            running.remove(id)
            task.didFailWithError(URLError(.badURL))
            return
        }
        let path = url.path(percentEncoded: false)
        Task { @MainActor in
            let data = await read(path)
            guard running.remove(id) != nil else { return }
            guard let data else {
                task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
                task.didFinish()
                return
            }
            let type = UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let headers = ["Content-Type": type.hasPrefix("text/") ? "\(type); charset=utf-8" : type, "Content-Length": String(data.count)]
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        running.remove(ObjectIdentifier(task))
    }
}
