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

    /// Each language server belongs to one project root.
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
    @ObservationIgnored private let completionIndex = ProjectCompletionIndex()
    @ObservationIgnored var folders: [String] = []
    /// Opens a file at a 0-based line and column; set by the project's view. Jumps go through `go(to:)`, which
    /// remembers where they left from.
    @ObservationIgnored var reveal: (EditorLocation) -> Void = { _ in }
    /// The file in front and its cursor, for Back to come to; set by the project's view.
    @ObservationIgnored var here: () -> EditorLocation? = { nil }
    /// Places jumped away from, the last at the end; Forward's after Back.
    private(set) var backStack: [EditorLocation] = []
    private(set) var forwardStack: [EditorLocation] = []

    @ObservationIgnored private var servers: [String: Task<LanguageServer?, Never>] = [:]
    @ObservationIgnored private var visibleWindows = Set<UUID>()
    @ObservationIgnored private var projectIdle: Task<Void, Never>?
    @ObservationIgnored private var serverIdle: [String: Task<Void, Never>] = [:]

    @ObservationIgnored private var dartIdle: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var sleepingDartRoots: [String: String] = [:]

    // A tab can stay open for hours. Keep its buffer, but release the analyzer until the next request.
    private func armDartIdle(_ key: String) {
        dartIdle[key]?.cancel()
        dartIdle[key] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard let self else { return }
            self.dartIdle[key] = nil
            guard self.status[key] == .running, let owner = self.servers.removeValue(forKey: key) else { return }
            self.status[key] = nil
            self.retried.remove(key)
            for path in self.endpoints.keys where self.endpoints[path]?["dart"] == owner {
                self.sleepingDartRoots[path] = String(key.dropFirst("dart|".count))
                self.endpoints[path]?["dart"] = nil
                self.diagnostics[path]?["dart"] = nil
            }
            await owner.value?.stop()
        }
    }

    private func dartActivity(_ path: String) {
        guard sleepingDartRoots[path] != nil || endpoints[path]?["dart"] != nil else { return }
        if sleepingDartRoots[path] != nil, let spec = main(for: path)?.spec {
            _ = server(spec, for: path)
        } else if let owner = endpoints[path]?["dart"], let key = servers.first(where: { $0.value == owner })?.key {
            armDartIdle(key)
        }
    }

    func appeared(in window: UUID) {
        visibleWindows.insert(window)
        projectIdle?.cancel()
        projectIdle = nil
    }

    func disappeared(in window: UUID) {
        guard visibleWindows.remove(window) != nil, visibleWindows.isEmpty else { return }
        projectIdle?.cancel()
        projectIdle = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, self.visibleWindows.isEmpty else { return }
            self.stopAll()
        }
    }

    /// Keep a warm server across a quick tab switch. Compare owners, since a root can be reopened.
    private func retireUnusedServers() {
        let used = Set(endpoints.values.flatMap { $0.values })
        for (key, owner) in servers where !used.contains(owner) && serverIdle[key] == nil {
            serverIdle[key] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self else { return }
                self.serverIdle[key] = nil
                guard self.servers[key] == owner,
                      !self.endpoints.values.contains(where: { $0.values.contains(owner) }) else { return }
                self.dartIdle.removeValue(forKey: key)?.cancel()
                self.servers[key] = nil
                self.status[key] = nil
                self.retried.remove(key)
                await owner.value?.stop()
            }
        }
    }
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var retried = Set<String>()
    @ObservationIgnored private var editors: [String: EditorLanguage] = [:]
    private var webRoots: [String: [String: String]] = [:]
    @ObservationIgnored private var current: [String: String] = [:]
    @ObservationIgnored private var revisions: [String: UUID] = [:]
    @ObservationIgnored private var scheduled: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var endpoints: [String: [String: Task<LanguageServer?, Never>]] = [:]
    @ObservationIgnored private var tails: [String: [String: Task<Void, Never>]] = [:]

    // Serialize notifications per document and server, including across close and immediate reopen.
    private func enqueue(_ path: String, _ id: String, _ send: @escaping @Sendable (LanguageServer) async -> Void) {
        guard let endpoint = endpoints[path]?[id] else { return }
        let previous = tails[path]?[id]
        tails[path, default: [:]][id] = Task {
            await previous?.value
            if let server = await endpoint.value { await send(server) }
        }
    }

    /// A server's completion as the editor takes it, able to ask the server for the rest once chosen.
    nonisolated static func editorCompletion(_ item: LSPCompletion, resolving server: LanguageServer) -> EditorCompletion {
        func range(_ range: LSPRange) -> EditorRange {
            EditorRange(startLine: range.start.line, startCharacter: range.start.character, endLine: range.end.line, endCharacter: range.end.character)
        }
        var completion = EditorCompletion(label: item.label, detail: item.detail, documentation: item.documentation, insert: item.insert, kind: item.kind)
        completion.replaces = item.replaces.map(range)
        completion.extraEdits = item.extraEdits.map { EditorEdit(range: range($0.range), text: $0.text) }
        completion.filterText = item.filterText
        completion.isSnippet = item.isSnippet
        completion.preselect = item.preselect
        completion.deprecated = item.deprecated
        completion.labelDetail = item.labelDetail
        completion.commitCharacters = Set(item.commitCharacters)
        if item.raw != .null {
            completion.resolve = { await server.resolve(item).map { editorCompletion($0, resolving: server) } }
        }
        return completion
    }

    func editor(for url: URL, text: String) -> EditorLanguage? {
        let path = url.path(percentEncoded: false)
        if let existing = editors[path] { return existing }
        let remoteWeb = !(host is LocalHost) && WebProjectRoots.needsLookup(path)
        let language = EditorLanguage()
        language.fileName = url.lastPathComponent
        let project = snippetProject(for: url)
        let root = repository(of: path)
        language.snippetVariables = [
            "TM_FILEPATH": path, "TM_DIRECTORY": (path as NSString).deletingLastPathComponent,
            "WORKSPACE_FOLDER": root, "WORKSPACE_NAME": (root as NSString).lastPathComponent,
            "RELATIVE_FILEPATH": String(path.dropFirst(root.count).drop(while: { $0 == "/" }))
        ]
        language.userSnippets = {
            UserSnippet.read(SnippetLibrary.store.data(forKey: UserSnippet.storageKey) ?? Data()).filter { $0.project == nil || $0.project == project }
        }
        language.projectNames = { [weak self] source in
            guard let self else { return [] }
            return await self.completionIndex.names(source, file: path, root: self.repository(of: path), host: self.host)
        }
        editors[path] = language
        current[path] = text
        revisions[path] = UUID()
        if remoteWeb {
            // Keep the editor usable during the remote probe. A reopened tab has a different editor.
            Task { [weak self, weak language] in
                guard let self, let language else { return }
                let identity = self.host.identity
                let root = self.repository(of: path)
                let found = try? await WebProjectRoots.find(path: path, repository: root, host: self.host)
                guard self.editors[path] === language, self.host.identity == identity else { return }
                self.webRoots[path] = found ?? [:]
                self.connect(language, url: url)
            }
        } else {
            connect(language, url: url)
        }
        return language
    }

    private func connect(_ language: EditorLanguage, url: URL) {
        let path = url.path(percentEncoded: false)
        guard let (spec, languageID) = main(for: path), let revision = revisions[path],
              let text = current[path] else { return }
        configure(language, url: url, spec: spec)
        let ext = url.pathExtension.lowercased()
        for each in [spec] + others(for: path) {
            endpoints[path, default: [:]][each.id] = self.server(each, for: path)
            let id = each.languages[ext] ?? languageID
            enqueue(path, each.id) { await $0.open(path, languageID: id, text: text, revision: revision) }
        }
    }

    // Replace closures that captured the previous server, including completion and navigation.
    private func configure(_ language: EditorLanguage, url: URL, spec: LanguageServerSpec) {
        let path = url.path(percentEncoded: false)
        let server = self.server(spec, for: path)
        // Companions answer beside the main server: TypeScript in a Vue file's script, Angular in templates.
        let companions = companions(for: path).map { self.server($0, for: path) }
        let all = [server] + companions
        language.complete = { line, character, trigger in
            // Every server at once, each answer in its place: the main server's first, then the companions'.
            let answers = await withTaskGroup(of: (Int, [(LSPCompletion, LanguageServer)], Bool).self) { group in
                for (index, each) in all.enumerated() {
                    group.addTask {
                        guard let server = await each.value,
                              let answer = try? await server.completionList(path, at: LSPPosition(line: line, character: character), trigger: trigger) else { return (index, [], false) }
                        return (index, answer.items.map { ($0, server) }, answer.isIncomplete)
                    }
                }
                var collected: [(Int, [(LSPCompletion, LanguageServer)], Bool)] = []
                for await answer in group { collected.append(answer) }
                return collected.sorted { $0.0 < $1.0 }
            }
            let items = answers.flatMap(\.1).map { item, server in
                Self.editorCompletion(item, resolving: server)
            }
            return (items, answers.contains { $0.2 })
        }
        language.signatureTriggers = []
        Task { [weak language] in
            var triggers = Set<String>()
            for each in all { if let server = await each.value { triggers.formUnion(await server.signatureTriggers) } }
            language?.signatureTriggers = triggers
        }
        language.signature = { line, character, trigger in
            for each in all {
                guard let server = await each.value,
                      let help = try? await server.signatureHelp(path, at: LSPPosition(line: line, character: character), trigger: trigger) else { continue }
                let signature = help.signatures[help.active]
                let active = signature.parameters.indices.contains(help.activeParameter) ? signature.parameters[help.activeParameter] : nil
                return EditorSignature(label: signature.label, documentation: signature.documentation, active: active,
                                       overloads: help.signatures.count > 1 ? "\(help.active + 1)/\(help.signatures.count)" : nil)
            }
            return nil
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
        language.open = { [weak self] location in self?.go(to: location) }
        language.fixes = { [weak self] line, character in await self?.fixes(path, line: line, character: character) ?? [] }
        language.sync = { [weak self] text in await self?.sync(url, text: text) }
        Task { [weak language] in
            guard let server = await server.value else { return }
            var triggers = await server.triggerCharacters
            for companion in companions { if let other = await companion.value { triggers.formUnion(await other.triggerCharacters) } }
            if !triggers.isEmpty { language?.triggerCharacters = triggers }
        }
    }

    // MARK: Navigation

    /// Opens a place, remembering the one left for Back (⌃-), as VS Code does.
    func go(to location: EditorLocation) {
        if let current = here(), !(current.path == location.path && current.line == location.line) {
            backStack.append(current)
            if backStack.count > 100 { backStack.removeFirst() }
            forwardStack.removeAll()
        }
        reveal(location)
    }

    func goBack() {
        guard let place = backStack.popLast() else { return }
        if let current = here() { forwardStack.append(current) }
        reveal(place)
    }

    func goForward() {
        guard let place = forwardStack.popLast() else { return }
        if let current = here() { backStack.append(current) }
        reveal(place)
    }

    /// The servers of a file: its main one, then companions such as TypeScript in a Vue file.
    private func answering(_ path: String) async -> [LanguageServer] {
        guard let (spec, _) = main(for: path) else { return [] }
        var found: [LanguageServer] = []
        for each in [spec] + companions(for: path) {
            if let server = await server(each, for: path).value { found.append(server) }
        }
        return found
    }

    /// F12: the definitions of the symbol at the cursor.
    func definitions(_ url: URL, text: String, at position: (line: Int, character: Int)) async -> [EditorLocation] {
        guard let language = editor(for: url, text: text) else { return [] }
        await sync(url, text: text)
        return await language.define(position.line, position.character)
    }

    func counts(_ url: URL, at point: LSPPosition) async -> (uses: Int?, implementations: Int?) {
        let path = url.path(percentEncoded: false)
        var uses: Int?, implementations: Int?
        for server in await answering(path) {
            if Task.isCancelled { break }
            if uses == nil, await server.findsReferences {
                uses = try? await server.references(path, at: point).filter { $0.path != path || $0.range.start != point }.count
            }
            if Task.isCancelled { break }
            if implementations == nil, await server.findsImplementations {
                implementations = try? await server.implementation(path, at: point).count
            }
        }
        return (uses, implementations)
    }

    func hierarchy(_ url: URL, text: String, at point: (Int, Int), relation: LanguageServer.Relation) async throws -> (LanguageServer, [LanguageServer.HierarchyItem]) {
        let path = url.path(percentEncoded: false)
        _ = editor(for: url, text: text)
        await sync(url, text: text)
        let servers = await answering(path)
        guard !servers.isEmpty else { throw LSPError(String(localized: "No language server runs for this file.")) }
        var supported = false
        for server in servers {
            if let roots = try await server.roots(path, at: .init(line: point.0, character: point.1), relation: relation) {
                supported = true
                if !roots.isEmpty { return (server, roots) }
            }
        }
        throw LSPError(supported ? String(localized: "No hierarchy at this position.") : String(localized: "Hierarchy unavailable for this language."))
    }

    func declarations(_ url: URL, text: String, at position: (line: Int, character: Int)) async throws -> [CodeUsage] {
        try await locations(url, text: text, at: position, asking: { await $0.findsDeclarations }, unsupported: String(localized: "This language’s server can’t find declarations.")) {
            try await $0.declaration($1, at: $2)
        }
    }

    /// ⇧F12: every use of the symbol at the cursor, with its declaration, each with its line's text; an error says
    /// why there are none.
    func usages(_ url: URL, text: String, at position: (line: Int, character: Int)) async throws -> [CodeUsage] {
        try await locations(url, text: text, at: position, asking: { await $0.findsReferences }, unsupported: String(localized: "This language's server can't find usages.")) {
            try await $0.references($1, at: $2)
        }
    }

    /// ⌘F12: the implementations of the interface, protocol or method at the cursor.
    func implementations(_ url: URL, text: String, at position: (line: Int, character: Int)) async throws -> [CodeUsage] {
        try await locations(url, text: text, at: position, asking: { await $0.findsImplementations }, unsupported: String(localized: "This language's server can't find implementations.")) {
            try await $0.implementation($1, at: $2)
        }
    }

    private func locations(_ url: URL, text: String, at position: (line: Int, character: Int), asking: (LanguageServer) async -> Bool, unsupported: String,
                           _ request: (LanguageServer, String, LSPPosition) async throws -> [LSPLocation]) async throws -> [CodeUsage] {
        let path = url.path(percentEncoded: false)
        let servers = await answering(path)
        guard !servers.isEmpty else { throw LSPError(String(localized: "No language server runs for this file.")) }
        _ = editor(for: url, text: text)
        await sync(url, text: text)
        var able = false
        for server in servers where await asking(server) {
            able = true
            let found = try await request(server, path, LSPPosition(line: position.line, character: position.character))
            if !found.isEmpty { return await previewed(found) }
        }
        if !able { throw LSPError(unsupported) }
        return []
    }

    /// The places with their lines' text, sorted by file and line, without repeats.
    private func previewed(_ found: [LSPLocation]) async -> [CodeUsage] {
        var texts: [String: [Substring]] = [:]
        var usages: [CodeUsage] = []
        var seen = Set<String>()
        for location in found {
            let start = location.range.start
            guard seen.insert("\(location.path):\(start.line):\(start.character)").inserted else { continue }
            if texts[location.path] == nil {
                let text: String
                if let open = current[location.path] {
                    text = open
                } else {
                    text = (try? await host.read(location.path)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                }
                texts[location.path] = text.split(separator: "\n", omittingEmptySubsequences: false)
            }
            let lines = texts[location.path] ?? []
            let line = lines.indices.contains(start.line) ? String(lines[start.line]) : ""
            let length = location.range.end.line == start.line ? max(location.range.end.character - start.character, 0) : 0
            usages.append(CodeUsage(location: EditorLocation(path: location.path, line: start.line, character: start.character), text: line, length: length,
                                    preview: lines.indices.contains(start.line) ? lines[max(0, start.line - 3)...min(lines.count - 1, start.line + 3)].joined(separator: "\n") : ""))
        }
        return usages.sorted { ($0.location.path, $0.location.line, $0.location.character) < ($1.location.path, $1.location.line, $1.location.character) }
    }

    /// ⌥⌘O: the file's types, functions and properties.
    func symbols(_ url: URL, text: String) async -> [CodeSymbol] {
        let path = url.path(percentEncoded: false)
        _ = editor(for: url, text: text)
        await sync(url, text: text)
        for server in await answering(path) {
            if let found = try? await server.documentSymbols(path), !found.isEmpty { return found.map(CodeSymbol.init) }
        }
        return []
    }

    /// ⌘T: symbols across the project by name, from the servers of the file in front, else of any open file.
    func workspaceSymbols(_ query: String, near url: URL?) async -> [CodeSymbol] {
        var paths = url.map { [$0.path(percentEncoded: false)] } ?? []
        paths += editors.keys.sorted()
        var asked = Set<ObjectIdentifier>()
        for path in paths {
            for server in await answering(path) where asked.insert(ObjectIdentifier(server)).inserted {
                guard await server.findsWorkspaceSymbols, let found = try? await server.workspaceSymbols(query), !found.isEmpty else { continue }
                return found.prefix(200).map(CodeSymbol.init)
            }
        }
        return []
    }

    /// Sends the text now and waits until the servers have it, before a question about it.
    func sync(_ url: URL, text: String) async {
        let path = url.path(percentEncoded: false)
        guard current[path] == text else { return }
        dartActivity(path)
        flush(path)
        for task in (tails[path] ?? [:]).values { await task.value }
    }

    private func invalidate(_ path: String) {
        diagnostics[path] = nil
        problemsBySource[path] = nil
        if problems[path] != nil { problems[path] = nil }
        editors[path]?.problems = []
    }

    func changed(_ url: URL, text: String) {
        let path = url.path(percentEncoded: false)
        guard let last = current[path], !last.utf8.elementsEqual(text.utf8) else { return }
        current[path] = text
        revisions[path] = UUID()
        invalidate(path)
        dartActivity(path)
        guard endpoints[path] != nil else { return }
        scheduled[path]?.cancel()
        scheduled[path] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.flush(path)
        }
    }

    private func flush(_ path: String) {
        guard let timer = scheduled.removeValue(forKey: path), let text = current[path],
              let revision = revisions[path] else { return }
        timer.cancel()
        for id in (endpoints[path] ?? [:]).keys {
            enqueue(path, id) { await $0.change(path, text: text, revision: revision) }
        }
    }

    /// Fixes from each server with a problem at the position — the language's server and its linters — the
    /// preferred first.
    func highlights(_ url: URL, text: String, at point: LSPPosition) async -> [Int: [NSRange]]? {
        let path = url.path(percentEncoded: false)
        await sync(url, text: text)
        for server in await answering(path) {
            guard !Task.isCancelled else { return nil }
            guard let ranges = try? await server.highlights(path, at: point) else { continue }
            var lines: [Int: [NSRange]] = [:]
            for range in ranges where range.start.line == range.end.line && range.start.character >= 0 && range.end.character > range.start.character {
                lines[range.start.line, default: []].append(NSRange(location: range.start.character, length: range.end.character - range.start.character))
            }
            return lines
        }
        return nil
    }

    func hints(_ url: URL, text: String) async -> [Int: String] {
        let path = url.path(percentEncoded: false)
        let parts = text.components(separatedBy: "\n")
        let end = LSPPosition(line: parts.count - 1, character: parts.last?.utf16.count ?? 0)
        await sync(url, text: text)
        for server in await answering(path) {
            if let result = try? await server.inlayHints(path, end: end), !result.isEmpty {
                return result.mapValues { $0.joined(separator: "  ·  ") }
            }
        }
        return [:]
    }

    func refactorings(_ url: URL, text: String, selection: EditorRange, action: EditorAction) async -> [EditorFix] {
        let path = url.path(percentEncoded: false)
        await sync(url, text: text)
        guard current[path] == text else { return [] }
        let version = revisions[path]
        let range = LSPRange(start: .init(line: selection.startLine, character: selection.startCharacter),
                             end: .init(line: selection.endLine, character: selection.endCharacter))
        let filters: [String] = switch action {
        case .fixes: []
        case .imports: ["source.organizeImports"]
        case .inlineVariable: ["refactor.inline"]
        case .extractConstant, .extractVariable, .extractMethod: ["refactor.extract"]
        default: ["refactor", "source.organizeImports"]
        }
        var result: [EditorFix] = []
        for server in await answering(path) {
            guard let actions = try? await server.codeActions(path, range: range, problems: [], only: filters) else { continue }
            for item in actions where !item.edits.isEmpty || item.command != nil {
                if action == .fixes {
                    let title = item.title.lowercased()
                    guard title.contains("wrap with") || title.contains("remove this widget") || title.contains("remove widget") else { continue }
                }
                if !filters.isEmpty, let kind = item.kind, !filters.contains(where: { kind == $0 || kind.hasPrefix($0 + ".") }) { continue }
                let words: [String] = switch action {
                case .extractVariable: ["variable", "local", "переменн"]
                case .extractConstant: ["constant", "констант"]
                case .extractMethod: ["method", "function", "метод", "функци"]
                default: []
                }
                let name = (item.title + " " + (item.kind ?? "")).lowercased()
                let preferred = words.isEmpty ? item.isPreferred : words.contains(where: name.contains)
                result.append(EditorFix(title: item.title, isPreferred: preferred) { [weak self] in
                    guard let self, self.revisions[path] == version, self.current[path] == text else { return }
                    if !item.edits.isEmpty, await self.apply(item.edits) != true { return }
                    if let command = item.command { try? await server.run(command) }
                })
            }
        }
        guard revisions[path] == version else { return [] }
        return result.sorted { $0.isPreferred && !$1.isPreferred }
    }

    private func fixes(_ path: String, line: Int, character: Int) async -> [EditorFix] {
        let revision = revisions[path]
        var found: [EditorFix] = []
        let here = LSPPosition(line: line, character: character)
        for (_, entry) in diagnostics[path] ?? [:] {
            let at = entry.items.filter { item in
                EditorProblem.contains(start: (item.range.start.line, item.range.start.character),
                                       end: (item.range.end.line, item.range.end.character), point: (line, character))
            }
            let range = at.first?.range ?? LSPRange(start: here, end: here)
            let server = entry.server
            guard let actions = try? await server.codeActions(path, range: range, problems: at) else { continue }
            for action in actions {
                found.append(EditorFix(title: action.title, isPreferred: action.isPreferred) { [weak self] in
                    guard self?.revisions[path] == revision else { return }
                    if !action.edits.isEmpty, await self?.apply(action.edits) != true { return }
                    if let command = action.command { try? await server.run(command) }
                })
            }
        }
        guard revisions[path] == revision else { return [] }
        return found.sorted { $0.isPreferred && !$1.isPreferred }
    }

    private func applyFromServer(_ edits: [String: [LSPTextEdit]]) async -> Bool {
        await apply(edits)
    }

    /// The file formatted by its server; nil when it has no formatter or nothing changed.
    func format(_ url: URL, text: String, tabSize: Int, insertSpaces: Bool) async -> String? {
        let path = url.path(percentEncoded: false)
        guard let (spec, _) = main(for: path), let server = await server(spec, for: path).value, await server.formats else { return nil }
        await sync(url, text: text)
        guard current[path] == text else { return nil }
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
        if let text = current[path] { await sync(url, text: text) }
        let edits = try await server.rename(path, at: LSPPosition(line: position.line, character: position.character), to: name)
        guard !edits.isEmpty else { throw LSPError(String(localized: "There is no symbol to rename here.")) }
        return edits
    }

    func saved(_ url: URL, text: String) {
        let path = url.path(percentEncoded: false)
        // A remote write may finish after another edit. Never announce unsaved text as saved.
        guard let latest = current[path], latest.utf8.elementsEqual(text.utf8) else { return }
        dartActivity(path)
        flush(path)
        for id in (endpoints[path] ?? [:]).keys {
            enqueue(path, id) { await $0.save(path) }
        }
    }

    func closed(_ url: URL) {
        let path = url.path(percentEncoded: false)
        sleepingDartRoots[path] = nil
        webRoots[path] = nil
        scheduled.removeValue(forKey: path)?.cancel()
        revisions[path] = nil
        current[path] = nil
        invalidate(path)
        editors[path] = nil
        for id in (endpoints[path] ?? [:]).keys {
            enqueue(path, id) { await $0.close(path) }
        }
        endpoints[path] = nil
        retireUnusedServers()
        let closing = tails[path] ?? [:]
        Task { [weak self] in
            for task in closing.values { await task.value }
            if self?.tails[path] == closing { self?.tails[path] = nil }
        }
    }

    private func serverKey(_ spec: LanguageServerSpec, path: String) -> String {
        spec.id + "|" + root(of: path, for: spec)
    }

    func status(for spec: LanguageServerSpec, url: URL) -> Status? {
        status[serverKey(spec, path: url.path(percentEncoded: false))]
    }

    func retry(_ spec: LanguageServerSpec, url: URL) {
        let key = serverKey(spec, path: url.path(percentEncoded: false))
        switch status[key] {
        case .failed?, .missing?: restart(spec, key: key)
        default: break
        }
    }

    private func restart(_ spec: LanguageServerSpec, key: String) {
        let paths = endpoints.keys.filter {
            endpoints[$0]?[spec.id] != nil && serverKey(spec, path: $0) == key
        }
        servers[key] = nil
        retried.remove(key)
        status[key] = paths.isEmpty ? nil : .starting
        for path in paths { reconnect(spec, path: path) }
    }

    /// Only reconnect roots that were missing this executable.
    func install(_ spec: LanguageServerSpec, url: URL) async {
        let key = serverKey(spec, path: url.path(percentEncoded: false))
        guard case .missing? = status[key], let install = spec.install else { return }
        status[key] = .starting
        do {
            let result = try await host.run(install, in: folders.first ?? "/", timeout: .seconds(900))
            guard result.status == 0 else {
                status[key] = .failed(result.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600).description)
                return
            }
        } catch {
            status[key] = .failed(error.localizedDescription)
            return
        }
        // Vue's existing install command also supplies TypeScript and its Vue plugin.
        if spec.id == "vue" {
            for companion in companions(for: url.path(percentEncoded: false)) where companion.id == "typescript" {
                retry(companion, url: url)
            }
        }
        restart(spec, key: key)
        for other in status.keys where other.hasPrefix(spec.id + "|") {
            if case .missing? = status[other] { restart(spec, key: other) }
        }
    }

    private func reconnect(_ spec: LanguageServerSpec, path: String) {
        guard let language = editors[path], let primary = main(for: path),
              let text = current[path], let revision = revisions[path] else { return }
        endpoints[path, default: [:]][spec.id] = server(spec, for: path)
        let languageID = spec.languages[(path as NSString).pathExtension.lowercased()] ?? primary.languageID
        enqueue(path, spec.id) { await $0.open(path, languageID: languageID, text: text, revision: revision) }
        configure(language, url: URL(filePath: path), spec: primary.spec)
    }

    @discardableResult
    func stopAll() -> Task<Void, Never>? {
        projectIdle?.cancel()
        projectIdle = nil
        generation = UUID()
        webRoots.removeAll()
        for path in editors.keys { closed(URL(filePath: path)) }
        for timer in serverIdle.values { timer.cancel() }
        serverIdle.removeAll()
        for timer in dartIdle.values { timer.cancel() }
        dartIdle.removeAll()
        let closing = tails.values.flatMap { $0.values }
        tails.removeAll()
        let running = servers.values
        for task in running { task.cancel() }
        servers = [:]
        retried.removeAll()
        status.removeAll()
        guard !running.isEmpty || !closing.isEmpty else { return nil }
        return Task {
            for task in closing { await task.value }
            await withTaskGroup(of: Void.self) { group in
                for task in running { group.addTask { await task.value?.stop() } }
            }
        }
    }

    /// The server for a file's language and root, started once.
    private func server(_ spec: LanguageServerSpec, for path: String) -> Task<LanguageServer?, Never> {
        // A request may resume after its original owner was closed. Never launch from a cache directory.
        if spec.id == "dart", isDartDependency(path), dartOwner(path) == nil { return Task { nil } }
        let root = root(of: path, for: spec)
        let key = spec.id + "|" + root
        serverIdle.removeValue(forKey: key)?.cancel()
        if spec.id == "dart" { armDartIdle(key) }
        if let running = servers[key] { return running }
        let host = host
        let generation = self.generation
        // Asked while the editor draws; the status changes after.

        let task = Task<LanguageServer?, Never> { [weak self] in
            guard self?.generation == generation else { return nil }
            if !spec.isLinter { self?.status[key] = .starting }
            do {
                let server = try await LanguageServer.start(spec, root: root, on: host)
                guard self?.generation == generation else { await server.stop(); return nil }
                if !spec.isLinter { self?.status[key] = .running }
                self?.follow(server, key: key)
                // A command's edits come back as the server's own request.
                await server.onApplyEdit { [weak self] edits in await self?.applyFromServer(edits) ?? false }
                return server
            } catch {
                guard self?.generation == generation else { return nil }
                let message = error.localizedDescription
                // A linter that isn't there is simply left out; the main server's status is what shows.
                if !spec.isLinter {
                    self?.status[key] = message.contains("No ") && message.contains("language server") || message.contains("unavailable")
                        ? .missing(install: spec.install) : .failed(message)
                }
                return nil
            }
        }
        servers[key] = task
        if spec.id == "dart" {
            // Publish the new owner before reconnecting so every buffer shares one process.
            for (file, folder) in sleepingDartRoots where folder == root {
                reconnect(spec, path: file)
                sleepingDartRoots[file] = nil
            }
        }
        return task
    }

    private func follow(_ server: LanguageServer, key: String) {
        guard let owner = servers[key] else { return }
        Task { [weak self] in
            for await published in server.diagnostics {
                guard let self else { return }
                guard self.servers[key] == owner, self.endpoints[published.path]?[server.spec.id] == owner,
                      self.revisions[published.path] == published.revision else { continue }
                let list = published.items.map { item in
                    EditorProblem(start: (item.range.start.line, item.range.start.character), end: (item.range.end.line, item.range.end.character),
                                  severity: EditorProblem.Severity(rawValue: item.severity.rawValue) ?? .error,
                                  message: item.source.map { "\(item.message) (\($0))" } ?? item.message)
                }
                self.problemsBySource[published.path, default: [:]][server.spec.id] = list
                self.diagnostics[published.path, default: [:]][server.spec.id] = (server, published.items)
                self.refreshProblems(published.path)
            }
            guard let self, self.servers[key] == owner else { return }
            self.servers[key] = nil
            let spec = server.spec
            let affected = self.endpoints.keys.filter { self.endpoints[$0]?[spec.id] == owner }
            for path in affected {
                self.diagnostics[path]?[spec.id] = nil
                self.problemsBySource[path]?[spec.id] = nil
                self.refreshProblems(path)
            }
            guard !affected.isEmpty else { self.status[key] = nil; return }
            // One automatic retry per root prevents a broken executable from looping.
            guard self.retried.insert(key).inserted else {
                if !spec.isLinter { self.status[key] = .failed(String(localized: "Language server stopped unexpectedly.")) }
                return
            }
            if !spec.isLinter { self.status[key] = .starting }
            for path in affected { self.reconnect(spec, path: path) }
        }
    }

    private func refreshProblems(_ path: String) {
        var seen = Set<EditorProblem>()
        let sources = problemsBySource[path] ?? [:]
        let all = sources.sorted { $0.key < $1.key }.flatMap(\.value).filter { seen.insert($0).inserted }
        problems[path] = sources.isEmpty ? nil : all
        editors[path]?.problems = all
    }

    /// The file's main server and its language id; none for a server that needs a project root it isn't in.
    func main(for path: String) -> (spec: LanguageServerSpec, languageID: String)? {
        if !(host is LocalHost), WebProjectRoots.needsLookup(path), webRoots[path] == nil { return nil }
        guard let found = LanguageServerSpec.forFile((path as NSString).lastPathComponent), applies(found.spec, to: path) else { return nil }
        return found
    }

    func companions(for path: String) -> [LanguageServerSpec] {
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
        if spec.id == "dart", isDartDependency(path) { return dartOwner(path) != nil }
        return !spec.needsRoot || foundRoot(of: path, for: spec) != nil
    }

    private func isDartDependency(_ path: String) -> Bool {
        let env = ProcessInfo.processInfo.environment
        return DartAnalysisRoot.isDependency(path, cache: host is LocalHost ? env["PUB_CACHE"] : nil,
                                             sdk: host is LocalHost ? env["FLUTTER_ROOT"] : nil)
    }

    private func dartOwner(_ path: String) -> String? {
        if let root = sleepingDartRoots[path] { return root }
        if let owner = endpoints[path]?["dart"],
           let key = servers.first(where: { $0.value == owner })?.key {
            return String(key.dropFirst("dart|".count))
        }
        let active = servers.keys.filter { $0.hasPrefix("dart|") }.map { String($0.dropFirst("dart|".count)) }
        let packages = active.isEmpty && host is LocalHost ? folders.filter {
            !isDartDependency($0 + "/") && FileManager.default.fileExists(atPath: ($0 as NSString).appendingPathComponent("pubspec.yaml"))
        } : []
        return DartAnalysisRoot.owner(active: active, packages: packages)
    }

    /// The nearest folder above the file with one of the language's root files, within its repository; the
    /// repository on other hosts.
    private func root(of path: String, for spec: LanguageServerSpec) -> String {
        if spec.id == "dart", isDartDependency(path), let owner = dartOwner(path) { return owner }
        // Dart handles nested packages under one application root, including example apps.
        // Do not widen analysis to an unrelated parent directory or an entire monorepo.
        let repo = repository(of: path)
        if spec.id == "dart", host is LocalHost,
           FileManager.default.fileExists(atPath: (repo as NSString).appendingPathComponent("pubspec.yaml")) {
            return repo
        }
        return foundRoot(of: path, for: spec) ?? repo
    }

    func snippetProject(for url: URL) -> String {
        host.identity + "|" + repository(of: url.path(percentEncoded: false))
    }

    private func repository(of path: String) -> String {
        folders.filter { path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }.max(by: { $0.count < $1.count })
            ?? (path as NSString).deletingLastPathComponent
    }

    /// Resolve required roots only from markers actually present on the project host.
    private func foundRoot(of path: String, for spec: LanguageServerSpec) -> String? {
        let repository = repository(of: path)
        guard host is LocalHost else { return webRoots[path]?[spec.id] }
        var folder = (path as NSString).deletingLastPathComponent
        let manager = FileManager.default
        while folder.count >= repository.count {
            let names = (try? manager.contentsOfDirectory(atPath: folder)) ?? []
            for marker in spec.rootMarkers(for: path) {
                if marker.hasPrefix("*.") ? names.contains(where: { $0.hasSuffix(String(marker.dropFirst())) }) : names.contains(marker) { return folder }
            }
            if folder == "/" { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }
}

/// A place Find Usages or Go to Implementation found, with its line's text.
struct CodeUsage: Identifiable, Hashable {
    let location: EditorLocation
    let text: String
    /// The symbol's length on the line, to mark it.
    let length: Int
    var preview: String = ""
    var id: String { "\(location.path):\(location.line):\(location.character)" }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A type, function or property a server named.
struct CodeSymbol: Identifiable, Hashable {
    let name: String
    let kind: Int
    let container: String?
    let location: EditorLocation
    var id: String { "\(location.path):\(location.line):\(location.character):\(name)" }

    init(_ symbol: LSPSymbol) {
        name = symbol.name
        kind = symbol.kind
        container = symbol.container
        location = EditorLocation(path: symbol.location.path, line: symbol.location.range.start.line, character: symbol.location.range.start.character)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// LSP's SymbolKind as an SF Symbol.
    var systemImage: String {
        switch kind {
        case 5, 10, 23: "c.square"            // class, enum, struct
        case 11: "i.square"                   // interface
        case 6, 9, 12: "f.square"             // method, constructor, function
        case 7, 8, 13, 14, 22: "p.square"     // property, field, variable, constant, enum member
        case 2, 3, 4: "shippingbox"           // module, namespace, package
        default: "number.square"
        }
    }
}
