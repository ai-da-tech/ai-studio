import CodeEditing
import SwiftUI
import WebKit

/// A Swagger or OpenAPI description in Swagger UI, which comes with the app (App/SwaggerUI, from swagger-ui-dist).
struct SwaggerPreview: NSViewRepresentable {
    let text: String
    let file: URL

    /// Swagger UI's script and styles, read once.
    @MainActor private static let assets: (bundle: String, css: String)? = {
        guard let bundle = Bundle.main.url(forResource: "swagger-ui-bundle", withExtension: "js").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }),
              let css = Bundle.main.url(forResource: "swagger-ui", withExtension: "css").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) else { return nil }
        return (bundle, css)
    }()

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
        guard coordinator.shown != text || coordinator.file != file else { return }
        coordinator.shown = text
        coordinator.file = file
        guard let assets = Self.assets else {
            view.loadHTMLString("<p>Swagger UI is missing from the app.</p>", baseURL: nil)
            return
        }
        view.loadHTMLString(OpenAPISpec.page(text, fileName: file.lastPathComponent, bundle: assets.bundle, css: assets.css), baseURL: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var shown: String?
        var file: URL?

        #if DEBUG
        /// `-StudioDemoSnapshot <folder>` saves the page as `swagger.png` there once it has loaded, for screenshots.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let folder = UserDefaults.standard.string(forKey: "StudioDemoSnapshot") else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard let image = try? await webView.takeSnapshot(configuration: nil), let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
                try? png.write(to: URL(filePath: folder).appending(path: "swagger.png"))
            }
        }
        #endif

        /// Links in the description open in the browser; the page itself stays.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" { NSWorkspace.shared.open(url) }
            return url.fragment != nil && url.scheme == "about" ? .allow : .cancel
        }
    }
}
