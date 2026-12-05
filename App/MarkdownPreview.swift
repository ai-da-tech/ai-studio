import CodeEditing
import Environments
import SwiftUI
import WebKit

/// A Markdown file as GitHub shows it. Its images are read through the project's host, so they show for files on
/// an SSH host or in a sandbox too; a link to another file opens it in AI Studio, a web link in the browser.
struct MarkdownPreview: NSViewRepresentable {
    let text: String
    let file: URL
    let host: any ProjectHost
    /// Opens a file of the project the page links to.
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = context.coordinator
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.open = open
        guard coordinator.shown != text || coordinator.file != file else { return }
        coordinator.shown = text
        coordinator.file = file
        let folder = file.deletingLastPathComponent()
        let html = MarkdownHTML.page(text, title: file.lastPathComponent)
        let host = host
        coordinator.loading?.cancel()
        coordinator.loading = Task { @MainActor in
            var page = await Self.embedImages(html, folder: folder, host: host)
            // ```plantuml blocks as their diagrams, once PlantUML is installed.
            if let plantuml = ToolUpdates.plantUML.installed?.executable {
                page = await PlantUML.embed(in: page) { source in try? await PlantUML.render(source, with: plantuml).joined() }
            }
            guard !Task.isCancelled else { return }
            view.loadHTMLString(page, baseURL: folder)
        }
    }

    /// Relative images become data URLs, read through the host: a page from a string can't reach files itself.
    private static func embedImages(_ html: String, folder: URL, host: any ProjectHost) async -> String {
        var page = html
        let sources = Set(html.matches(of: /<img src="([^"]+)"/).map { String($0.1) })
        for source in sources where !source.contains("://") && !source.hasPrefix("data:") {
            let decoded = source.replacingOccurrences(of: "&amp;", with: "&").removingPercentEncoding ?? source
            let path = decoded.hasPrefix("/") ? decoded : folder.appending(path: decoded).standardizedFileURL.path(percentEncoded: false)
            guard let data = try? await host.read(path), data.count < 8_000_000 else { continue }
            let type = switch (path as NSString).pathExtension.lowercased() {
            case "svg": "image/svg+xml"
            case "jpg", "jpeg": "image/jpeg"
            case "gif": "image/gif"
            case "webp": "image/webp"
            default: "image/png"
            }
            page = page.replacingOccurrences(of: "src=\"\(source)\"", with: "src=\"data:\(type);base64,\(data.base64EncodedString())\"")
        }
        return page
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var shown: String?
        var file: URL?
        var loading: Task<Void, Never>?
        var open: (URL) -> Void = { _ in }

        #if DEBUG
        /// `-StudioDemoSnapshot <folder>` saves the page as `markdown.png` there once it has loaded, for screenshots.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let folder = UserDefaults.standard.string(forKey: "StudioDemoSnapshot") else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard let image = try? await webView.takeSnapshot(configuration: nil), let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
                try? png.write(to: URL(filePath: folder).appending(path: "markdown.png"))
            }
        }
        #endif

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            // A heading on this page.
            if let current = webView.url, url.fragment != nil, url.absoluteString.hasPrefix(current.absoluteString.components(separatedBy: "#")[0] + "#") {
                return .allow
            }
            if url.isFileURL {
                var plain = URLComponents(url: url, resolvingAgainstBaseURL: false)
                plain?.fragment = nil
                if let file = plain?.url { open(file.standardizedFileURL) }
            } else {
                NSWorkspace.shared.open(url)
            }
            return .cancel
        }
    }
}
