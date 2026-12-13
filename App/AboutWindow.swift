import AppKit
import SwiftUI

/// "About AIStudio" in the app menu: the app's own window in place of the standard panel, which had nothing but the
/// name and the version.
struct AboutButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("About \(SoftwareUpdate.appName)") {
            openWindow(id: "about")
            NSApp.activate()
        }
    }
}

/// The app's icon, name, version, what it is, where its code and releases are, and the open-source code it is built with.
struct AboutView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 96, height: 96)
                Text(verbatim: SoftwareUpdate.appName)
                    .font(.title.weight(.semibold))
                Text("Version \(Self.version) (\(Self.build))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text(Self.summary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
                HStack(spacing: 14) {
                    Link("Source Code", destination: Self.repository)
                    Link("Releases", destination: Self.repository.appending(path: "releases"))
                    Button("Check for Updates…") {
                        openWindow(id: "updates")
                        NSApp.activate()
                    }
                    .buttonStyle(.link)
                }
                .font(.callout)
                .padding(.top, 8)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Built with")
                        .font(.headline)
                    ForEach(Self.components, id: \.name) { component in
                        HStack(alignment: .firstTextBaseline) {
                            Link(destination: component.url) { Text(verbatim: component.name) }
                            Spacer()
                            Text(verbatim: component.license)
                                .foregroundStyle(.secondary)
                        }
                        .font(.callout)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
            }
            .frame(height: 210)

            Divider()

            Text("© 2026 ai-da · Apache License 2.0")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
        }
        .frame(width: 420)
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    #if EDITOR_ONLY
    private static let summary: LocalizedStringKey = "A code editor for folders: languages, Git, the terminal, runs and the debugger."
    private static let repository = URL(string: "https://github.com/ai-da-tech/editor")!
    #else
    private static let summary: LocalizedStringKey = "An open, model-agnostic AI assistant for macOS: agents, tasks and chats, with the code editor, databases and clusters beside them."
    private static let repository = URL(string: "https://github.com/ai-da-tech/ai-studio")!
    #endif

    private struct Component {
        let name: String
        let license: String
        let url: URL
    }

    private static let components: [Component] = {
        var list = [
            Component(name: "CodeEditSourceEditor", license: "MIT", url: URL(string: "https://github.com/CodeEditApp/CodeEditSourceEditor")!),
            Component(name: "GRDB.swift", license: "MIT", url: URL(string: "https://github.com/groue/GRDB.swift")!),
            Component(name: "SwiftTerm", license: "MIT", url: URL(string: "https://github.com/migueldeicaza/SwiftTerm")!),
            Component(name: "swagger-ui", license: "Apache 2.0", url: URL(string: "https://github.com/swagger-api/swagger-ui")!),
            Component(name: "tree-sitter", license: "MIT", url: URL(string: "https://github.com/tree-sitter/tree-sitter")!),
            Component(name: "tree-sitter-vue", license: "MIT", url: URL(string: "https://github.com/tree-sitter-grammars/tree-sitter-vue")!),
        ]
        #if !EDITOR_ONLY
        list.append(Component(name: "MCP Swift SDK", license: "MIT / Apache 2.0", url: URL(string: "https://github.com/modelcontextprotocol/swift-sdk")!))
        #endif
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }()
}
