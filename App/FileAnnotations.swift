import CodeEditing
import Environments
import SwiftUI
import LanguageServers

struct FileAnnotations: View {
    let project: ProjectView
    let buffer: FileBuffer
    let marks: DebugMarks
    @AppStorage("editor.vision") private var vision = true
    @State private var lensRevision: Key?
    @State private var selection: NSRange?
    @AppStorage("editor.occurrences") private var occurrences = true
    @AppStorage("editor.guides") private var guides = true
    @State private var visible: ClosedRange<Int>?
    @AppStorage("editor.inlay") private var inlay = false
    @AppStorage("editor.gitMarks") private var gitMarks = false
    @AppStorage("editor.inlineBlame") private var blame = false
    @State private var baseline: String?
    @State private var restore: EditorProposal.Block?
    @State private var pending: EditorProposal?
    @State private var expected = ""
    private struct Key: Equatable {
        let url: URL
        let revision: Int
        let enabled: Bool
        var base: String? = nil
    }
    private func loadLenses() async {
        let key = Key(url: buffer.url, revision: buffer.revision, enabled: vision)
        if key != lensRevision {
            marks.lenses = [:]
            lensRevision = key
        }
        guard vision, let visible, buffer.text.utf8.count < 250_000 else { return }
        do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
        marks.lenses = marks.lenses.filter { visible.contains($0.key) }
        let languages = project.workspace.languages
        let url = buffer.url
        let revision = buffer.revision
        let symbols = await languages.symbols(url, text: buffer.text)
        for symbol in symbols where [5, 6, 9, 10, 11, 12, 23].contains(symbol.kind) {
            let line = symbol.location.line
            guard visible.contains(line), marks.lenses[line] == nil else { continue }
            guard !Task.isCancelled, buffer.revision == revision else { return }
            let point = (line, symbol.location.character)
            let counts = await languages.counts(url, at: .init(line: line, character: point.1))
            guard !Task.isCancelled, buffer.revision == revision else { return }
            var links: [DebugMarks.Lens] = []
            if let count = counts.uses {
                links.append(.init(String(localized: "Usages") + " · \(count)") {
                    guard buffer.revision == revision else { return }
                    project.showReferences(url, buffer, point, implementations: false)
                })
            }
            if let count = counts.implementations, count > 0 {
                links.append(.init(String(localized: "Implementations") + " · \(count)") {
                    guard buffer.revision == revision else { return }
                    project.showReferences(url, buffer, point, implementations: true)
                })
            }
            marks.lenses[line] = links
        }
    }

    var body: some View {
        let url = buffer.url
        let change = project.workspace.changes.change(at: FileTree.key(url))
        let bookmarks = project.files.session.state.bookmarks.filter { $0.url == url }.map(\.line)
        Color.clear
            .onAppear {
                selection = marks.selection
                marks.selectionChanged = { selection = $0 }
                visible = marks.visibleLines
                marks.scrolled = { visible = $0 }
            }
            .onDisappear {
                marks.selectionChanged = nil
                marks.highlights = nil
                marks.widgetSpans = []
                marks.scrolled = nil
                marks.lenses = [:]
            }
            .task(id: Key(url: url, revision: buffer.revision, enabled: vision, base: visible?.description)) {
                await loadLenses()
            }
            .task(id: Key(url: url, revision: buffer.revision, enabled: occurrences, base: selection?.description)) {
                marks.highlights = nil
                guard occurrences, selection?.length == 0, buffer.text.utf8.count < 250_000 else { return }
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                guard let cursor = marks.cursor else { return }
                let point = LSPPosition(line: cursor.line, character: cursor.character)
                let result = await project.workspace.languages.highlights(url, text: buffer.text, at: point)
                if !Task.isCancelled { marks.highlights = result }
            }
            .task(id: Key(url: url, revision: buffer.revision, enabled: guides)) {
                marks.widgetSpans = []
                guard guides, url.pathExtension == "dart", buffer.text.utf8.count < 250_000 else { return }
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                let text = buffer.text
                let spans = await Task.detached { FlutterGuides.spans(in: text) }.value
                if !Task.isCancelled { marks.widgetSpans = spans }
            }
            .onChange(of: bookmarks, initial: true) { marks.bookmarks = Set(bookmarks) }
            .task(id: Key(url: url, revision: 0, enabled: blame && project.hasGit && !buffer.isDirty, base: buffer.savedText)) {
                marks.authors = [:]
                guard blame, project.hasGit, !buffer.isDirty, buffer.text.utf8.count < 500_000 else { return }
                let host = project.files.host
                do {
                    try await Task.sleep(for: .milliseconds(500))
                    let place = try await GitHistory.place(of: url.path(percentEncoded: false), on: host)
                    let lines = try await GitRepository(root: place.repository, host: host).blame(place.path)
                    try Task.checkCancellation()
                    var names: [Int: String] = [:]
                    for line in lines where !line.isUncommitted { names[line.number - 1] = line.author + " · " + line.short }
                    marks.authors = names
                } catch { return }
            }
            .task(id: Key(url: url, revision: buffer.revision, enabled: inlay)) {
                marks.hints = [:]
                guard inlay, buffer.text.utf8.count < 250_000 else { return }
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                let hints = await project.workspace.languages.hints(url, text: buffer.text)
                if !Task.isCancelled { marks.hints = hints }
            }
            .task(id: "\(url)|\(gitMarks)|\(change?.file.id ?? "")|\(buffer.savedText.hashValue)") {
                baseline = nil
                guard gitMarks, let change else { return }
                let versions = await GitChanges.versions(of: change.file, in: change.root, on: project.files.host)
                if !Task.isCancelled { baseline = versions.old }
            }
            .task(id: Key(url: url, revision: buffer.revision, enabled: baseline != nil, base: baseline ?? buffer.savedText)) {
                marks.changes = [:]
                marks.revertLine = nil
                guard buffer.text.utf8.count < 500_000 else { return }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                let text = buffer.text, base = baseline ?? buffer.savedText
                guard !base.utf8.elementsEqual(text.utf8) else { return }
                let proposal = await Task.detached(priority: .utility) { EditorProposal(original: text, proposed: base) }.value
                guard !Task.isCancelled, !proposal.blocks.isEmpty else { return }
                var ids: [Int: Int] = [:]
                let last = max(0, text.components(separatedBy: "\n").count - 1)
                for block in proposal.blocks {
                    if block.range.isEmpty { ids[min(last, block.range.lowerBound)] = block.id }
                    for i in block.range { ids[i] = block.id }
                }
                marks.changes = ids.mapValues { proposal.blocks[$0].proposed.isEmpty }
                marks.revertLine = { line in
                    guard let id = ids[line] else { return }
                    expected = text
                    pending = proposal
                    restore = proposal.blocks[id]
                }
            }
            .sheet(item: $restore) { block in
                VStack(alignment: .leading) {
                    Text("Revert Change").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading) {
                            Text(verbatim: "− " + block.original).foregroundStyle(.red)
                            Text(verbatim: "+ " + block.proposed).foregroundStyle(.green)
                        }.font(.code()).textSelection(.enabled)
                    }
                    HStack {
                        Spacer()
                        Button("Cancel") { restore = nil }.keyboardShortcut(.cancelAction)
                        Button("Revert Change") {
                            if let pending, buffer.text.utf8.elementsEqual(expected.utf8) {
                                let edit = pending.edit(for: block)
                                _ = marks.replace(edit.range, with: edit.text, expected: expected)
                            }
                            restore = nil
                        }.disabled(buffer.savingFile || !buffer.text.utf8.elementsEqual(expected.utf8))
                    }
                }.padding().frame(width: 560, height: 330)
            }
    }
}
