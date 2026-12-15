import Browsing
import Environments
import Store
import StudioArt
import SwiftUI
import WebKit

/// The preview beside a conversation: whether it shows, and its page. One per project — switching tasks keeps the
/// page — and one for the chats outside projects.
@MainActor @Observable
final class PreviewModel {
    var isOpen = false
    let page: PreviewPage
    /// The SSH host the project lives on, whose servers' links open here too.
    let projectHosts: [String]
    /// Bumped to put the cursor in the address bar.
    var addressFocus = 0

    init(host: (any ProjectHost)?, projectHosts: [String] = []) {
        page = PreviewPage(host: host)
        self.projectHosts = projectHosts
    }

    /// Whether a link clicked in the conversation opens here rather than in the browser.
    func opens(_ url: URL) -> Bool {
        PreviewLinks.opensInPanel(url, projectHosts: projectHosts, shown: isOpen ? page.url : nil)
    }

    func show(_ url: URL) {
        withAnimation(.snappy) { isOpen = true }
        Task { await page.open(url) }
    }

    /// Shows or hides the panel; shown empty, it waits for an address.
    func toggle() {
        withAnimation(.snappy) { isOpen.toggle() }
        if isOpen, page.url == nil { addressFocus += 1 }
        if !isOpen { page.isPicking = false }
    }
}

/// The previews kept while AI Studio runs.
@MainActor enum PreviewPanels {
    private static var models: [String: PreviewModel] = [:]

    /// The project's: it reaches the project's servers where they run.
    static func model(for project: Project) -> PreviewModel {
        let key = project.id.uuidString
        if let model = models[key] { return model }
        let hosts: [String] = if case .ssh(let host, _) = project.environment { [host] } else { [] }
        let model = PreviewModel(host: Self.isLocal(project) ? nil : ProjectHosts.host(for: project), projectHosts: hosts)
        models[key] = model
        return model
    }

    private static func isLocal(_ project: Project) -> Bool {
        if case .local = project.environment { true } else { false }
    }

    /// The chats', on this Mac.
    static var chats: PreviewModel {
        if let model = models["chats"] { return model }
        let model = PreviewModel(host: nil)
        models["chats"] = model
        return model
    }
}

extension FocusedValues {
    /// The preview of the conversation shown, for View → Show Preview.
    @Entry var previewPanel: PreviewModel?
}

/// View → Show Preview (⌥⌘P).
struct PreviewCommands: Commands {
    @FocusedValue(\.previewPanel) private var preview

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(preview?.isOpen == true ? LocalizedStringKey("Hide Preview") : LocalizedStringKey("Show Preview")) { preview?.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(preview == nil)
        }
    }
}

/// The button over a conversation that shows or hides its preview.
struct PreviewToggle: View {
    let preview: PreviewModel

    var body: some View {
        Button { preview.toggle() } label: {
            Image(systemName: "globe")
                .foregroundStyle(preview.isOpen ? StudioColor.accent : .secondary)
        }
        .help("Preview: a web page beside the conversation, to show the agent its elements (⌥⌘P)")
        .accessibilityLabel(preview.isOpen ? Text("Hide Preview") : Text("Show Preview"))
    }
}

/// The conversation with its preview at the right, the width the user gave it kept.
struct PreviewSplit<Conversation: View>: View {
    let preview: PreviewModel
    let session: AgentSession
    @ViewBuilder let conversation: Conversation

    var body: some View {
        RememberedSplit(storageKey: "PreviewPanelShare", minLeading: 360, minTrailing: 340, defaultFraction: 0.5, hidesTrailing: !preview.isOpen) {
            conversation
                // A link to a server of this Mac or of the project's host opens beside the answer; the rest in the browser.
                .environment(\.openURL, OpenURLAction { url in
                    guard preview.opens(url) else { return .systemAction }
                    preview.show(url)
                    return .handled
                })
        } trailing: {
            PreviewPanel(model: preview, session: session)
        }
        .focusedSceneValue(\.previewPanel, preview)
    }
}

/// The panel: an address bar with back, forward and reload, Pick Element and Open in Browser, and the page.
struct PreviewPanel: View {
    let model: PreviewModel
    let session: AgentSession
    /// Whether a picked element goes with a picture of it as well as its description.
    @AppStorage("PreviewAttachesPicture") private var attachesPicture = true
    @State private var address = ""
    @FocusState private var addressFocused: Bool

    private var page: PreviewPage { model.page }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            content
        }
        .onChange(of: page.url, initial: true) {
            if !addressFocused { address = page.url?.absoluteString ?? "" }
        }
        .onChange(of: model.addressFocus) { addressFocused = true }
        .onChange(of: model.isOpen) { if !model.isOpen { addressFocused = false } }
        // A pick goes into the message of the conversation shown now.
        .task(id: ObjectIdentifier(session)) {
            let session = session
            page.picked = { pick, picture in insert(pick, picture: picture, into: session) }
        }
    }

    private var bar: some View {
        HStack(spacing: 6) {
            Button(action: page.back) { Image(systemName: "chevron.left") }
                .disabled(!page.canGoBack)
                .help("Back")
                .accessibilityLabel("Back")
            Button(action: page.forward) { Image(systemName: "chevron.right") }
                .disabled(!page.canGoForward)
                .help("Go Forward")
                .accessibilityLabel("Go Forward")
            if page.isLoading {
                Button(action: page.stopLoading) { Image(systemName: "xmark") }
                    .help("Stop Loading")
                    .accessibilityLabel("Stop Loading")
            } else {
                Button(action: page.reload) { Image(systemName: "arrow.clockwise") }
                    .disabled(page.url == nil)
                    .help("Reload")
                    .accessibilityLabel("Reload")
            }
            TextField("Address", text: $address, prompt: Text(verbatim: "localhost:3000"))
                .textFieldStyle(.roundedBorder)
                .focused($addressFocused)
                .onSubmit {
                    let typed = address
                    addressFocused = false
                    Task { await page.open(typed) }
                }
                .onExitCommand {
                    address = page.url?.absoluteString ?? ""
                    addressFocused = false
                }
            Toggle(isOn: Binding(get: { page.isPicking }, set: { page.isPicking = $0 })) {
                Image(systemName: "cursorarrow.rays")
            }
            .toggleStyle(.button)
            .disabled(page.webView == nil || page.url == nil)
            .help("Pick Element: click one on the page to put it in the message for the agent — Esc cancels")
            .accessibilityLabel("Pick Element")
            Button {
                if let url = page.url { NSWorkspace.shared.open(url) }
            } label: { Image(systemName: "arrow.up.right.square") }
                .disabled(page.url == nil)
                .help("Open in Browser")
                .accessibilityLabel("Open in Browser")
            Menu {
                Toggle("Attach a Picture of the Element", isOn: $attachesPicture)
                Divider()
                Button("Close Page") {
                    page.close()
                    address = ""
                }
                .disabled(page.webView == nil)
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More")
                .accessibilityLabel("More")
            Button { model.toggle() } label: { Image(systemName: "sidebar.right") }
                .help("Hide Preview (⌥⌘P)")
                .accessibilityLabel("Hide Preview")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 40)
    }

    @ViewBuilder private var content: some View {
        if let webView = page.webView, page.url != nil {
            PreviewWebView(webView: webView)
                .overlay(alignment: .top) {
                    if let failure = page.failure { banner(Text(verbatim: failure), symbol: "exclamationmark.triangle", tint: StudioColor.failure) }
                }
                .overlay(alignment: .bottom) {
                    if page.isPicking {
                        banner(Text("Click an element to pick it · Esc cancels"), symbol: "cursorarrow.rays", tint: StudioColor.accent)
                            .allowsHitTesting(false)
                    }
                }
                .animation(.snappy, value: page.isPicking)
        } else {
            VStack {
                EmptyPage(symbol: "globe", title: "Preview",
                          message: "Type an address above, or click a link to localhost in an agent’s answer. Pick Element puts what you point at into the message.")
                if let failure = page.failure {
                    Text(verbatim: failure)
                        .font(.callout)
                        .foregroundStyle(StudioColor.failure)
                        .padding(.bottom, 20)
                }
            }
        }
    }

    private func banner(_ text: Text, symbol: String, tint: Color) -> some View {
        Label { text } icon: { Image(systemName: symbol) }
            .font(.callout)
            .lineLimit(2)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.5)))
            .padding(10)
            .transition(.opacity)
    }

    /// The element's description into the message, under what is typed, and its picture with the files.
    private func insert(_ pick: ElementPick, picture: Data?, into session: AgentSession) {
        session.draft = ElementPick.insert(pick.quote(page: page.url), into: session.draft)
        guard attachesPicture, let picture else { return }
        let file = FileManager.default.temporaryDirectory.appending(path: "Element \(UUID().uuidString.prefix(8)).png")
        if (try? picture.write(to: file)) != nil { session.draftFiles.append(file) }
    }
}

/// The page's web view, kept by the page: the panel only shows it.
private struct PreviewWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        embed(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if webView.superview !== container { embed(in: container) }
    }

    private func embed(in container: NSView) {
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}
