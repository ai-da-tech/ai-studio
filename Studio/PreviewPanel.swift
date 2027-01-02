import Browsing
import Environments
import Store
import StudioArt
import SwiftUI
import WebKit

/// The preview beside a conversation: whether it shows, and its page. One per project — switching tasks keeps the
/// page — and one for the chats outside projects.
@MainActor @Observable
final class PreviewModel: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    private(set) var agent: BrowserSurface?
    private(set) var viewport = CGSize(width: 1280, height: 800)
    var personal: BrowserSurface?
    var showsAgent = false {
        willSet {
            if newValue != showsAgent { surface?.inspect("close") }
        }
    }
    var surface: BrowserSurface? { showsAgent ? agent : personal }
    var address = ""

    func showAgent(_ view: WKWebView?, size: CGSize?) {
        guard let view else {
            agent?.inspect("close")
            agent = nil
            showsAgent = false
            return
        }
        if agent?.webView !== view { agent = BrowserSurface(view, fixedViewport: true) }
        if !isOpen, showsAgent, view.window != nil { agent?.inspect("show") }
        if let size {
            viewport = size
            agent?.setFrameSize(size)
        }
        showsAgent = true
        isOpen = true
    }

    func detach(session: AgentSession) {
        guard window == nil else { return }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 780),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = String(localized: "Preview")
        panel.contentMinSize = CGSize(width: 340, height: 240)
        panel.delegate = self
        window = panel
        panel.contentView = NSHostingView(rootView: PreviewPanel(model: self, session: session, detached: true)
            .focusedSceneValue(\.previewPanel, self))
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
    }

    var isOpen = false
    let page: PreviewPage
    /// Bumped to put the cursor in the address bar.
    var addressFocus = 0

    init(host: (any ProjectHost)?) {
        page = PreviewPage(host: host)
    }

    /// Web links stay inside Studio. Other schemes retain their system handlers.
    func opens(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host() != nil
    }

    @ObservationIgnored private var pendingOpen: UUID?

    func show(_ url: URL) {
        showsAgent = false
        if !isOpen, personal?.window != nil { personal?.inspect("show") }
        window?.makeKeyAndOrderFront(nil)
        pendingOpen = nil
        guard !isOpen, page.webView == nil else {
            isOpen = true
            Task { await page.open(url) }
            return
        }
        // Creating the first WKWebView can occupy the main thread for several frames.
        let request = UUID()
        pendingOpen = request
        var transaction = Transaction()
        transaction.addAnimationCompletion(criteria: .removed) { [weak self] in
            Task { @MainActor in
                guard let self, self.isOpen, self.pendingOpen == request else { return }
                self.pendingOpen = nil
                await self.page.open(url)
            }
        }
        withTransaction(transaction) { isOpen = true }
    }

    func submit(_ address: String) {
        pendingOpen = nil
        Task { await page.open(address) }
    }

    /// Shows or hides the panel; shown empty, it waits for an address.
    func toggle() {
        if let window { window.close(); return }
        pendingOpen = nil
        isOpen.toggle()
        if isOpen, !showsAgent, page.url == nil { addressFocus += 1 }
        if !isOpen {
            page.isPicking = false
            surface?.inspect("close")
        } else if surface?.window != nil {
            surface?.inspect("show")
        }
    }
}

/// The previews kept while AI Studio runs.
@MainActor enum PreviewPanels {
    private static var models: [String: PreviewModel] = [:]

    /// The project's: it reaches the project's servers where they run.
    static func model(for project: Project) -> PreviewModel {
        let key = project.id.uuidString
        if let model = models[key] { return model }
        let model = PreviewModel(host: Self.isLocal(project) ? nil : ProjectHosts.host(for: project))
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
            let title: LocalizedStringKey = preview?.window != nil ? "Return to sidebar" : (preview?.isOpen == true ? "Hide Preview" : "Show Preview")
            Button(title) { preview?.toggle() }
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
        .accessibilityLabel(preview.window != nil ? Text("Return to sidebar") : (preview.isOpen ? Text("Hide Preview") : Text("Show Preview")))
    }
}

/// The conversation with its preview at the right, the width the user gave it kept.
struct PreviewSplit<Conversation: View>: View {
    let preview: PreviewModel
    let session: AgentSession
    @ViewBuilder let conversation: Conversation

    var body: some View {
        RememberedSplit(storageKey: "PreviewPanelShare", minLeading: 360, minTrailing: 340, defaultFraction: 0.5, hidesTrailing: !preview.isOpen || preview.window != nil, slidesTrailing: true) {
            conversation
                .environment(\.openURL, OpenURLAction { url in
                    guard preview.opens(url) else { return .systemAction }
                    preview.show(url)
                    return .handled
                })
        } trailing: {
            if preview.window == nil {
                PreviewPanel(model: preview, session: session)
            }
        }
        .focusedSceneValue(\.previewPanel, preview)
        #if DEBUG
        .task {
            guard Self.testing else { return }
            do {
                try await Task.sleep(for: .seconds(5))
                let meter = FrameMeter(view: NSApp.windows.first { $0.identifier?.rawValue == "main" }?.contentView)
                defer { meter.stop() }
                let port = UserDefaults.standard.integer(forKey: "StudioPreviewTestPort")
                for step in 0..<6 {
                    meter.measuring = true
                    if step == 0, port > 0, let url = URL(string: "http://127.0.0.1:\(port)/") {
                        preview.show(url)
                    } else {
                        preview.toggle()
                    }
                    try await Task.sleep(for: .milliseconds(600))
                    meter.measuring = false
                    try await Task.sleep(for: .milliseconds(250))
                }
                let loaded = port == 0 || preview.page.title == "Preview test"
                FileHandle.standardError.write(Data("preview-result \(meter.summary) loaded=\(loaded) closed=\(!preview.isOpen)\n".utf8))
            } catch { return }
        }
        #endif
    }

    #if DEBUG
    private static var testing: Bool {
        UserDefaults.standard.bool(forKey: "StudioDemo") && UserDefaults.standard.bool(forKey: "StudioTestPreview")
    }
    #endif
}

/// The panel: an address bar with back, forward and reload, Pick Element and Open in Browser, and the page.
struct PreviewPanel: View {
    let model: PreviewModel
    let session: AgentSession
    /// Whether a picked element goes with a picture of it as well as its description.
    @AppStorage("PreviewAttachesPicture") private var attachesPicture = true
    var detached = false
    private var address: String {
        get { model.address }
        nonmutating set { model.address = newValue }
    }
    @FocusState private var addressFocused: Bool

    private var page: PreviewPage { model.page }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if model.showsAgent, let agent = model.agent {
                ScrollView([.horizontal, .vertical]) {
                    browserHost(agent).frame(width: model.viewport.width, height: model.viewport.height)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                content
            }
        }
        .onChange(of: page.webView, initial: true) {
            if model.personal?.webView !== page.webView {
                model.personal?.inspect("close")
                model.personal = page.webView.map { BrowserSurface($0, fixedViewport: false) }
            }
        }
        .onChange(of: page.url) {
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
            if model.showsAgent {
                Label("Agent Browser", systemImage: "globe").lineLimit(1)
                Spacer(minLength: 0)
                Button("Show Preview") { model.showsAgent = false }
            } else {
                navigation
            }
            Button { model.surface?.inspect("show") } label: { Image(systemName: "hammer") }
                .disabled(model.surface == nil)
                .help("Web Inspector")
                .accessibilityLabel("Web Inspector")
            Button {
                if detached { model.window?.close() } else { model.detach(session: session) }
            } label: { Image(systemName: detached ? "sidebar.right" : "macwindow.on.rectangle") }
                .help(detached ? Text("Return to sidebar") : Text("Open in separate window"))
                .accessibilityLabel(detached ? Text("Return to sidebar") : Text("Open in separate window"))
            if !detached {
                Button { model.toggle() } label: { Image(systemName: "sidebar.right") }
                    .help("Hide Preview (⌥⌘P)")
                    .accessibilityLabel("Hide Preview")
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 40)
        .studioGlassBar()
    }

    @ViewBuilder private var navigation: some View {
        Group {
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
            TextField("Address", text: Binding(get: { address }, set: { address = $0 }), prompt: Text(verbatim: "localhost:3000"))
                .textFieldStyle(.roundedBorder)
                .focused($addressFocused)
                .onSubmit {
                    let typed = address
                    addressFocused = false
                    model.submit(typed)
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
            Menu {
                if model.agent != nil {
                    Button("Agent Browser") { model.showsAgent = true }
                }
                Button("Open in Browser") {
                    if let url = page.url { NSWorkspace.shared.open(url) }
                }.disabled(page.url == nil)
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
        }
    }

    private func browserHost(_ surface: BrowserSurface) -> BrowserHost {
        BrowserHost(surface: surface) { [model, detached] in
            (model.window != nil) == detached
        }
    }

    @ViewBuilder private var content: some View {
        if let surface = model.personal, page.url != nil {
            browserHost(surface)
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
            .glassEffect(.regular.tint(tint.opacity(0.25)), in: Capsule())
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
