import CodeEditing
import Environments
import Foundation
import LanguageServers
import Observation

/// A project's language servers: one per language and project root, started when a file of that language opens,
/// told of what the editor has, and asked for completions, definitions and problems.
@MainActor
@Observable
final class ProjectLanguages {
    enum Status: Equatable {
        case starting
        case running
        /// No server on the host; `install` sets one up where there is a way.
        case missing(install: String?)
        case failed(String)
    }

    /// By language id (`go`, `python`…).
    private(set) var status: [String: Status] = [:]
    /// Each open file's problems, by path: its main server's and its linters' together.
    private(set) var problems: [String: [EditorProblem]] = [:]
    @ObservationIgnored private var problemsBySource: [String: [String: [EditorProblem]]] = [:]
    /// The same as each server sent them, with their rule codes, for asking it for fixes.
    @ObservationIgnored private var diagnostics: [String: [String: (server: LanguageServer, items: [LSPDiagnostic])]] = [:]
    /// Makes edits by file path: open files in their editors, the rest on the host; set by the project's view.
    @ObservationIgnored var apply: ([String: [LSPTextEdit]]) async -> Bool = { _ in false }

    @ObservationIgnored var host: any ProjectHost = LocalHost()
    /// The repositories' folders on the host, the last stop when looking for a file's project root.
    @ObservationIgnored var folders: [String] = []
    /// Opens a file at a 0-based line, for ⌘-click to a definition.
    @ObservationIgnored var reveal: (String, Int) -> Void = { _, _ in }

    @ObservationIgnored private var servers: [String: Task<LanguageServer?, Never>] = [:]
    @ObservationIgnored private var editors: [String: EditorLanguage] = [:]
    /// The text each open file had when last sent, so an unchanged one isn't sent again.
    @ObservationIgnored private var sent: [String: String] = [:]

    /// The editor's language support for a file, starting its server and opening the file there; nil for a
    /// file no server knows.
    func editor(for url: URL, text: String) -> EditorLanguage? {
        let path = url.path(percentEncoded: false)
        if let existing = editors[path] { return existing }
        guard let (spec, languageID) = main(for: path) else { return nil }
        let language = EditorLanguage()
        editors[path] = language
        language.problems = problems[path] ?? []
        let server = self.server(spec, for: path)
        // Companions answer beside the main server: TypeScript in a Vue file's script, Angular in templates.
        let ext = url.pathExtension.lowercased()
        let companions = companions(for: path).map { (server: self.server($0, for: path), languageID: $0.languages[ext] ?? languageID) }
        let all = [server] + companions.map(\.server)
        language.complete = { line, character in
            var found: [LSPCompletion] = []
            for each in all {
                guard let server = await each.value else { continue }
                found += (try? await server.completion(path, at: LSPPosition(line: line, character: character))) ?? []
            }
            var seen = Set<String>()
            return found.filter { seen.insert($0.label + "|" + $0.insert).inserted }
                .map { EditorCompletion(label: $0.label, detail: $0.detail, documentation: $0.documentation, insert: $0.insert, kind: $0.kind) }
        }
        language.define = { line, character in
            for each in all {
                guard let server = await each.value else { continue }
                let found = (try? await server.definition(path, at: LSPPosition(line: line, character: character))) ?? []
                if !found.isEmpty { return found.map { EditorLocation(path: $0.path, line: $0.range.start.line, character: $0.range.start.character) } }
            }
            return []
        }
        language.hover = { line, character in
            for each in all {
                guard let server = await each.value else { continue }
                if let text = try? await server.hover(path, at: LSPPosition(line: line, character: character)), !text.isEmpty { return text }
            }
            return nil
        }
        for companion in companions {
            Task { await companion.server.value?.open(path, languageID: companion.languageID, text: text) }
        }
        // What Vue's server asks tsserver goes to the TypeScript server of the same file.
        if spec.id == "vue", let typescript = LanguageServerSpec.all.first(where: { $0.id == "typescript" }) {
            let tsserver = self.server(typescript, for: path)
            Task {
                await server.value?.onTSServerRequest { command, arguments in
                    guard let answer = try? await tsserver.value?.execute("typescript.tsserverRequest", [.string(command), arguments]) else { return nil }
                    return answer["body"] ?? answer
                }
            }
        }
        language.open = { [weak self] location in self?.reveal(location.path, location.line) }
        language.fixes = { [weak self] line, character in await self?.fixes(path, line: line, character: character) ?? [] }
        language.sync = { [weak self] text in await self?.sync(url, text: text) }
        // Linters beside it, such as Ruff for Python: their problems only.
        for linter in LanguageServerSpec.linters(for: url.lastPathComponent) {
            let lint = self.server(linter, for: path)
            Task { await lint.value?.open(path, languageID: languageID, text: text) }
        }
        sent[path] = text
        Task { [weak language] in
            guard let server = await server.value else { return }
            var triggers = await server.triggerCharacters
            for companion in companions { if let other = await companion.server.value { triggers.formUnion(await other.triggerCharacters) } }
            if !triggers.isEmpty { language?.triggerCharacters = triggers }
            await server.open(path, languageID: languageID, text: text)
        }
        return language
    }

    /// Sends the text now and waits until the servers have it, before a question about it.
    func sync(_ url: URL, text: String) async {
        let path = url.path(percentEncoded: false)
        guard editors[path] != nil, sent[path] != text, let (spec, _) = main(for: path) else { return }
        sent[path] = text
        for each in [spec] + others(for: path) {
            await server(each, for: path).value?.change(path, text: text)
        }
    }

    /// The editor's text changed; a moment's pause has passed.
    func changed(_ url: URL, text: String) {
        let path = url.path(percentEncoded: false)
        guard editors[path] != nil, sent[path] != text, let (spec, _) = main(for: path) else { return }
        sent[path] = text
        for each in [spec] + others(for: path) {
            let server = self.server(each, for: path)
            Task { await server.value?.change(path, text: text) }
        }
    }

    /// Fixes from each server with a problem at the position — the language's server and its linters — the
    /// preferred first.
    private func fixes(_ path: String, line: Int, character: Int) async -> [EditorFix] {
        var found: [EditorFix] = []
        let here = LSPPosition(line: line, character: character)
        for (_, entry) in diagnostics[path] ?? [:] {
            let at = entry.items.filter { item in
                (item.range.start.line, item.range.start.character) <= (line, character) && (line, character) <= (item.range.end.line, max(item.range.end.character, item.range.start.character + 1))
            }
            let range = at.first?.range ?? LSPRange(start: here, end: here)
            let server = entry.server
            guard let actions = try? await server.codeActions(path, range: range, problems: at) else { continue }
            for action in actions {
                found.append(EditorFix(title: action.title, isPreferred: action.isPreferred) { [weak self] in
                    if !action.edits.isEmpty { _ = await self?.apply(action.edits) }
                    if let command = action.command { try? await server.run(command) }
                })
            }
        }
        return found.sorted { $0.isPreferred && !$1.isPreferred }
    }

    private func applyFromServer(_ edits: [String: [LSPTextEdit]]) async -> Bool {
        await apply(edits)
    }

    /// The file formatted by its server; nil when it has no formatter or nothing changed.
    func format(_ url: URL, text: String, tabSize: Int, insertSpaces: Bool) async -> String? {
        let path = url.path(percentEncoded: false)
        guard let (spec, _) = main(for: path), let server = await server(spec, for: path).value, await server.formats else { return nil }
        changed(url, text: text)
        guard let edits = try? await server.format(path, tabSize: tabSize, insertSpaces: insertSpaces), !edits.isEmpty else { return nil }
        let formatted = LSPTextEdit.apply(edits, to: text)
        return formatted == text ? nil : formatted
    }

    /// The edits that rename the symbol at a position, by file path; an error says why there are none.
    func rename(_ url: URL, at position: (line: Int, character: Int), to name: String) async throws -> [String: [LSPTextEdit]] {
        let path = url.path(percentEncoded: false)
        guard let (spec, _) = main(for: path), let server = await server(spec, for: path).value else {
            throw LSPError(String(localized: "No language server runs for this file."))
        }
        guard await server.renames else { throw LSPError(String(localized: "This language's server can't rename.")) }
        let edits = try await server.rename(path, at: LSPPosition(line: position.line, character: position.character), to: name)
        guard !edits.isEmpty else { throw LSPError(String(localized: "There is no symbol to rename here.")) }
        return edits
    }

    func saved(_ url: URL) {
        let path = url.path(percentEncoded: false)
        guard editors[path] != nil, let (spec, _) = main(for: path) else { return }
        let server = self.server(spec, for: path)
        Task { await server.value?.save(path) }
    }

    func closed(_ url: URL) {
        let path = url.path(percentEncoded: false)
        guard editors.removeValue(forKey: path) != nil, let (spec, _) = main(for: path) else { return }
        sent[path] = nil
        for each in [spec] + others(for: path) {
            let server = self.server(each, for: path)
            Task { await server.value?.close(path) }
        }
    }

    /// Sets up a missing server with its install command, then tries again.
    func install(_ specID: String) async {
        guard let spec = LanguageServerSpec.all.first(where: { $0.id == specID }), let install = spec.install else { return }
        status[specID] = .starting
        do {
            let result = try await host.run(install, in: folders.first ?? "/", timeout: .seconds(900))
            guard result.status == 0 else {
                status[specID] = .failed(result.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600).description)
                return
            }
        } catch {
            status[specID] = .failed(error.localizedDescription)
            return
        }
        // Start again for the files open in that language.
        for key in servers.keys where key.hasPrefix(specID + "|") { servers[key] = nil }
        let open = editors.keys.filter { ([main(for: $0)?.spec].compactMap { $0 } + others(for: $0)).contains(spec) }
        for path in open {
            let server = self.server(spec, for: path)
            let text = sent[path] ?? ""
            let languageID = spec.languages[(path as NSString).pathExtension.lowercased()] ?? specID
            Task { await server.value?.open(path, languageID: languageID, text: text) }
        }
    }

    func stopAll() {
        let running = servers.values
        servers = [:]
        Task { for task in running { await task.value?.stop() } }
    }

    /// The server for a file's language and root, started once.
    private func server(_ spec: LanguageServerSpec, for path: String) -> Task<LanguageServer?, Never> {
        let root = root(of: path, for: spec)
        let key = spec.id + "|" + root
        if let running = servers[key] { return running }
        let host = host
        // Asked while the editor draws; the status changes after.
        Task { [weak self] in if !spec.isLinter, self?.status[spec.id] == nil { self?.status[spec.id] = .starting } }
        let task = Task<LanguageServer?, Never> { [weak self] in
            do {
                let server = try await LanguageServer.start(spec, root: root, on: host)
                if !spec.isLinter { self?.status[spec.id] = .running }
                self?.follow(server)
                // A command's edits come back as the server's own request.
                await server.onApplyEdit { [weak self] edits in await self?.applyFromServer(edits) ?? false }
                return server
            } catch {
                let message = error.localizedDescription
                // A linter that isn't there is simply left out; the main server's status is what shows.
                if !spec.isLinter {
                    self?.status[spec.id] = message.contains("No ") && message.contains("language server") || message.contains("unavailable")
                        ? .missing(install: spec.install) : .failed(message)
                }
                return nil
            }
        }
        servers[key] = task
        return task
    }

    private func follow(_ server: LanguageServer) {
        Task { [weak self] in
            for await published in server.diagnostics {
                let list = published.items.map { item in
                    EditorProblem(start: (item.range.start.line, item.range.start.character), end: (item.range.end.line, item.range.end.character),
                                  severity: EditorProblem.Severity(rawValue: item.severity.rawValue) ?? .error,
                                  message: item.source.map { "\(item.message) (\($0))" } ?? item.message)
                }
                guard let self else { return }
                self.problemsBySource[published.path, default: [:]][server.spec.id] = list
                self.diagnostics[published.path, default: [:]][server.spec.id] = (server, published.items)
                let all = (self.problemsBySource[published.path] ?? [:]).sorted { $0.key < $1.key }.flatMap(\.value)
                self.problems[published.path] = all
                self.editors[published.path]?.problems = all
            }
        }
    }

    /// The file's main server and its language id; none for a server that needs a project root it isn't in.
    func main(for path: String) -> (spec: LanguageServerSpec, languageID: String)? {
        guard let found = LanguageServerSpec.forFile((path as NSString).lastPathComponent), applies(found.spec, to: path) else { return nil }
        return found
    }

    private func companions(for path: String) -> [LanguageServerSpec] {
        let name = (path as NSString).lastPathComponent
        // With no main server (an .html file outside Angular), there's nothing to stand beside.
        guard main(for: path) != nil else { return [] }
        return LanguageServerSpec.companions(for: name).filter { applies($0, to: path) }
    }

    /// Companions and linters: the servers beside the main one.
    private func others(for path: String) -> [LanguageServerSpec] {
        companions(for: path) + LanguageServerSpec.linters(for: (path as NSString).lastPathComponent)
    }

    private func applies(_ spec: LanguageServerSpec, to path: String) -> Bool {
        !spec.needsRoot || foundRoot(of: path, for: spec) != nil
    }

    /// The nearest folder above the file with one of the language's root files, within its repository; the
    /// repository on other hosts.
    private func root(of path: String, for spec: LanguageServerSpec) -> String {
        foundRoot(of: path, for: spec) ?? repository(of: path)
    }

    private func repository(of path: String) -> String {
        folders.filter { path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }.max(by: { $0.count < $1.count })
            ?? (path as NSString).deletingLastPathComponent
    }

    /// The folder with one of the spec's root files, nil where there is none; on other hosts, the repository
    /// unless the spec needs a root of its own.
    private func foundRoot(of path: String, for spec: LanguageServerSpec) -> String? {
        let repository = repository(of: path)
        guard host is LocalHost else { return spec.needsRoot ? nil : repository }
        var folder = (path as NSString).deletingLastPathComponent
        let manager = FileManager.default
        while folder.count >= repository.count {
            let names = (try? manager.contentsOfDirectory(atPath: folder)) ?? []
            for marker in spec.roots {
                if marker.hasPrefix("*.") ? names.contains(where: { $0.hasSuffix(String(marker.dropFirst())) }) : names.contains(marker) { return folder }
            }
            if folder == "/" { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }
}
