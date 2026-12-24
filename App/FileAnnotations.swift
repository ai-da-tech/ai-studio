import CodeEditing
import Environments
import SwiftUI

struct FileAnnotations: View {
    let project: ProjectView
    let buffer: FileBuffer
    let marks: DebugMarks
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
    var body: some View {
        let url = buffer.url
        let change = project.workspace.changes.change(at: FileTree.key(url))
        let bookmarks = project.files.session.state.bookmarks.filter { $0.url == url }.map(\.line)
        Color.clear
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
