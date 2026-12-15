import Environments
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// An HTML file as a browser shows it, from the editor's text (unsaved changes too). The page and what it loads
/// beside it — styles, scripts, images, fonts by relative paths — are read through the project's host, so a file on
/// an SSH host or in a sandbox shows the same; a link to another file opens it in AI Studio, a web link in the browser.
struct HTMLPreview: NSViewRepresentable {
    let text: String
    let file: URL
    let host: any ProjectHost
    /// Opens a file of the project the page links to.
    let open: (URL) -> Void

    static let scheme = "studio-file"

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator.files, forURLScheme: Self.scheme)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.isInspectable = true
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.open = open
        coordinator.files.host = host
        guard coordinator.shown != text || coordinator.file != file else { return }
        coordinator.shown = text
        coordinator.file = file
        coordinator.files.page = (file.standardizedFileURL.path(percentEncoded: false), Data(text.utf8))
        guard let url = Self.url(of: file) else { return }
        view.load(URLRequest(url: url))
    }

    /// `studio-file://project/<path>`: the file's own path, so relative addresses resolve beside it.
    static func url(of file: URL) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "project"
        components.path = file.standardizedFileURL.path(percentEncoded: false)
        return components.url
    }

    /// The file a `studio-file` address stands for.
    static func file(of url: URL) -> URL? {
        guard url.scheme == scheme else { return nil }
        return URL(filePath: url.path(percentEncoded: false))
    }

    /// Serves the page from the editor's text and the files it loads from the host.
    @MainActor final class Files: NSObject, WKURLSchemeHandler {
        var host: (any ProjectHost)?
        /// The page's path and its text as the editor has it.
        var page: (path: String, data: Data)?
        private var running: Set<ObjectIdentifier> = []

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let id = ObjectIdentifier(task)
            running.insert(id)
            guard let url = task.request.url, let file = HTMLPreview.file(of: url) else {
                task.didFailWithError(URLError(.badURL))
                running.remove(id)
                return
            }
            let path = file.standardizedFileURL.path(percentEncoded: false)
            let page = page
            let host = host
            Task { @MainActor in
                let data: Data?
                if let page, page.path == path {
                    data = page.data
                } else {
                    data = try? await host?.read(path)
                }
                guard running.contains(id) else { return }
                running.remove(id)
                guard let data else {
                    task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
                    task.didFinish()
                    return
                }
                let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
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

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let files = Files()
        var shown: String?
        var file: URL?
        var open: (URL) -> Void = { _ in }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            // An anchor on this page.
            if let current = webView.url, url.fragment != nil,
               url.absoluteString.hasPrefix(current.absoluteString.components(separatedBy: "#")[0] + "#") {
                return .allow
            }
            if let file = HTMLPreview.file(of: url) {
                open(file.standardizedFileURL)
            } else if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" {
                NSWorkspace.shared.open(url)
            }
            return .cancel
        }
    }
}
