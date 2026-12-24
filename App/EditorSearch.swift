import AppKit
import CodeEditing
import Environments
import SwiftUI

extension ProjectView {
    var focusedCodeURL: URL? {
        if split.isFocused && showsSplit { return split.active }
        if case .file(let url) = activeTab { return url }
        return nil
    }

    func moveToIssue(_ url: URL, at: (Int, Int), forward: Bool) {
        let path = url.path(percentEncoded: false)
        let issues = (workspace.languages.problems[path] ?? []).filter { $0.severity <= .warning }
            .sorted { $0.start < $1.start }
        let target = forward ? issues.first { $0.start > at } ?? issues.first : issues.last { $0.start < at } ?? issues.last
        if let target { workspace.languages.go(to: .init(path: path, line: target.start.line, character: target.start.character)) }
    }

    func showInfo(_ action: EditorAction, _ url: URL, _ buffer: FileBuffer, _ at: (Int, Int)) {
        let languages = workspace.languages
        guard let editor = languages.editor(for: url, text: buffer.text) else { return }
        let revision = buffer.revision
        Task {
            var result: String?
            await editor.sync(buffer.text)
            switch action {
            case .quickDoc: result = await editor.hover(at.0, at.1)
            case .parameters:
                if let info = await editor.signature(at.0, at.1, nil) {
                    result = [info.label, info.documentation].compactMap { $0 }.joined(separator: "\n\n")
                }
            default:
                if let target = await languages.definitions(url, text: buffer.text, at: at).first {
                    var source = files.buffer(URL(filePath: target.path))?.text
                    if source == nil, let data = try? await files.host.read(target.path), data.count <= 4_000_000 {
                        source = String(data: data, encoding: .utf8)
                    }
                    if let source {
                        let lines = source.components(separatedBy: "\n")
                        result = target.path + "\n\n" + lines.dropFirst(max(0, target.line)).prefix(30).joined(separator: "\n")
                    }
                }
            }
            guard focusedCodeURL == url, revision == buffer.revision, navigationSheet == nil else { return }
            navigationSheet = .init(kind: .information(action.title, result ?? String(localized: "No information at this position.")))
        }
    }
}

struct EditorSearch: View {
    let project: ProjectView
    let action: EditorAction
    let close: () -> Void
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    @State private var files: [IndexedFile] = []
    @State private var symbols: [CodeSymbol] = []

    var body: some View {
        CommandPalette(items: items, close: close, prompt: LocalizedStringKey(action.title), queryChanged: { query = $0 })
            .task {
                guard action == .everywhere else { return }
                let roots = project.fileRoots.map { $0.path(percentEncoded: false) }
                project.fileIndex = await FileIndex.files(in: roots, on: project.files.host)
            }
            .task(id: SearchKey(query: query, count: project.fileIndex.count)) {
                guard action == .everywhere else { return }
                let index = project.fileIndex, term = query
                let matches = await Task.detached { FileIndex.search(term, in: index, count: 60) }.value
                guard !Task.isCancelled else { return }
                files = matches
                symbols = []
                guard !term.isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                let result = await project.workspace.languages.workspaceSymbols(term, near: project.focusedCodeURL)
                if !Task.isCancelled { symbols = result }
            }
    }
    private struct SearchKey: Equatable { let query: String; let count: Int }
    private var items: [PaletteItem] {
        let session = project.files.session.state
        if action == .bookmarks || action == .recentPlaces {
            return (action == .bookmarks ? session.bookmarks : session.edits).map { place in
                PaletteItem(id: "\(place.url.path):\(place.line)", title: "\(place.url.lastPathComponent):\(place.line + 1)",
                            subtitle: place.url.path, symbol: "bookmark") {
                    project.workspace.languages.go(to: .init(path: place.url.path(percentEncoded: false), line: place.line, character: place.column))
                }
            }
        }
        let open = project.files.urls
        var urls = session.recent.filter { action != .switchTabs || open.contains($0) }
        urls += open.filter { !urls.contains($0) }
        if action == .switchTabs, let current = project.focusedCodeURL { urls.removeAll { $0 == current } }
        var result = urls.map { url in
            PaletteItem(id: url.absoluteString, title: url.lastPathComponent, subtitle: url.path, symbol: "clock") { project.show(url) }
        }
        guard action == .everywhere else { return result }
        if let navigation = project.codeNavigation {
            var commands: [(EditorAction, (() -> Void)?)] = [
                (.assist, navigation.assist), (.zen, navigation.zen), (.focusCode, navigation.focusCode),
                (.presentCode, navigation.presentCode), (.panelProfiles, navigation.panelProfiles),
                (.refactor, navigation.refactor), (.extractVariable, navigation.extractVariable),
                (.extractMethod, navigation.extractMethod), (.extractConstant, navigation.extractConstant),
                (.inlineVariable, navigation.inlineVariable), (.imports, navigation.imports),
                (.implementations, navigation.implementations), (.workspaceSymbols, navigation.workspaceSymbols),
                (.bookmark, navigation.bookmark), (.switchTabs, navigation.switchTabs),
                (.back, navigation.back), (.forward, navigation.forward), (.prevIssue, navigation.prevIssue),
                (.parameters, navigation.parameters), (.peek, navigation.peek), (.recentFiles, navigation.recentFiles),
                (.goToFile, { project.showsGoToFile = true }),
                (.goToLine, navigation.goToLine), (.definition, navigation.definition), (.usages, navigation.usages),
                (.fileSymbols, navigation.fileSymbols), (.bookmarks, navigation.bookmarks), (.recentPlaces, navigation.recentPlaces),
                (.reopen, navigation.reopen), (.nextIssue, navigation.nextIssue), (.quickDoc, navigation.quickDoc),
                (.findInFiles, { project.showsFindInFiles = true }), (.saveAll, { Task { await project.files.saveAll() } })
            ]
            if let url = project.focusedCodeURL,
               let execute = project.workspace.debugger.marks(for: url.path(percentEncoded: false)).runEditorAction {
                let edits: [EditorAction] = [.selectLine, .selectWord, .duplicate, .delete, .up, .down, .above, .below,
                                             .toggleCase, .expand, .shrink, .nextMatch, .allMatches, .join, .blockComment,
                                             .finish, .moveScopeUp, .moveScopeDown, .deleteWordEnd, .smartPaste]
                for edit in edits { commands.append((edit, { execute(edit) })) }
            }
            for (key, run) in commands {
                if let run { result.append(PaletteItem(id: key.rawValue, title: key.title, subtitle: "", symbol: "command", action: run)) }
            }
        }
        for page in SettingsPage.shown {
            result.append(PaletteItem(id: "settings-" + page.id, title: String(localized: page.titleResource),
                                      subtitle: String(localized: "Settings"), symbol: "gearshape") { page.open(with: openSettings) })
        }
        for symbol in symbols.prefix(20) {
            result.append(PaletteItem(id: symbol.id, title: symbol.name, subtitle: symbol.location.path, symbol: "function") {
                project.workspace.languages.go(to: symbol.location)
            })
        }
        for file in files {
            let url = URL(filePath: file.root).appending(path: file.path)
            if !urls.contains(url) {
                result.append(PaletteItem(id: url.absoluteString, title: url.lastPathComponent, subtitle: file.path, symbol: "doc") {
                    project.openFound(file)
                })
            }
        }
        return result
    }
}

struct DoubleShift: NSViewRepresentable {
    let run: () -> Void
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.run = run }
    final class Monitor: NSView {
        var run: (() -> Void)?
        private var token: Any?
        private var last = 0.0
        override func viewDidMoveToWindow() {
            if let token { NSEvent.removeMonitor(token); self.token = nil }
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, self.window?.isKeyWindow == true, !self.isHiddenOrHasHiddenAncestor else { return }
                    guard event.type == .flagsChanged, [56, 60].contains(event.keyCode) else { self.last = 0; return }
                    guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .shift else { return }
                    if event.timestamp - self.last < 0.4 { self.last = 0; self.run?() } else { self.last = event.timestamp }
                }
                return event
            }
        }
    }
}
