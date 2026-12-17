import CodeEditing
import StudioArt
import SwiftUI
import WebKit

/// A PlantUML file as its diagrams, drawn again a moment after each edit. Without PlantUML yet, the offer to
/// install it — the native build, no Java.
struct PlantUMLPreview: View {
    let text: String
    let file: URL
    private var updates: ToolUpdates { ToolUpdates.plantUML }
    @State private var page: String?
    @State private var problem: String?

    var body: some View {
        if let installed = updates.installed {
            ZStack(alignment: .bottom) {
                if let page {
                    HTMLPage(html: page)
                } else if problem == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let problem {
                    Text(verbatim: problem)
                        .font(.code(-2))
                        .foregroundStyle(StudioColor.failure)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10))
                        .padding(8)
                }
            }
            .task(id: "\(installed.tag)\n\(text)") {
                if page != nil { try? await Task.sleep(for: .milliseconds(400)) }
                guard !Task.isCancelled else { return }
                do {
                    let svgs = try await PlantUML.render(text, with: installed.executable)
                    guard !Task.isCancelled else { return }
                    page = PlantUML.page(svgs, title: file.lastPathComponent)
                    problem = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    problem = error.localizedDescription
                }
            }
        } else {
            Form {
                Section {
                    ReleaseToolRow(label: "Diagrams", updates: updates, removeTitle: "Remove PlantUML")
                } footer: {
                    Text("PlantUML draws the diagram here: its native build for Apple silicon, without Java or Graphviz. The source is a switch away.")
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task { if updates.state == .idle { await updates.check(quietly: true) } }
        }
    }
}

/// A page of HTML from a string; links open in the browser.
struct HTMLPage: NSViewRepresentable {
    let html: String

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
        guard context.coordinator.shown != html else { return }
        context.coordinator.shown = html
        view.loadHTMLString(html, baseURL: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var shown: String?

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            if url.scheme == "http" || url.scheme == "https" { NSWorkspace.shared.open(url) }
            return .cancel
        }
    }
}
