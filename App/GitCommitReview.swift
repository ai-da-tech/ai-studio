import CodeEditing
import Environments
import StudioArt
import SwiftUI
import SourceControl

/// A commit read across the whole Git page, as JetBrains opens a commit's changes: its files on the left, the
/// chosen file's diff over the rest with the language's colours; ↑ and ↓ (or the arrows) go from file to file.
struct GitCommitReview: View {
    let git: ProjectGit
    let entry: GitLogEntry
    let close: () -> Void
    @State var file: GitCommitFile?
    @State private var files: [GitCommitFile] = []
    @State private var diff: FileDiff?
    @State private var colours: [Int: [SyntaxRun]] = [:]
    @State private var error: String?
    private let wrapping = DiffWrapping()

    private var wraps: Bool { wrapping.wraps(file?.path) }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            // The files at a width of their own, kept as dragged: an HSplitView gave the list a sliver with the
            // letters only, the names cut away.
            RememberedSplit(storageKey: "GitReviewFiles", minLeading: 220, minTrailing: 420, panel: .resizableLeading) {
                List(files, selection: $file) { changed in
                    HStack(spacing: 6) {
                        FileIcon(fileName: (changed.path as NSString).lastPathComponent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: (changed.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: changed.oldPath.map { "← \($0)" } ?? (changed.path as NSString).deletingLastPathComponent)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        }
                        Spacer(minLength: 4)
                        Text(verbatim: changed.letter).font(.code(-2).weight(.bold)).foregroundStyle(changed.kind.color)
                    }
                    .tag(changed)
                    .help(Text(verbatim: changed.path))
                }
                .listStyle(.sidebar)
            } trailing: {
                diffPane
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: entry.id) { await load() }
        .task(id: file) { await loadDiff() }
        .onExitCommand(perform: close)
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Button(action: close) { Label("Log", systemImage: "chevron.left") }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help("Back to the log (Esc)")
            Text(verbatim: entry.subject).font(.headline).lineLimit(1)
            Text(verbatim: entry.short).font(.code()).foregroundStyle(.secondary)
            Text(verbatim: entry.author).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if let index = files.firstIndex(where: { $0 == file }) {
                Text("\(index + 1) of \(files.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            Button { step(-1) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.borderless).keyboardShortcut(.upArrow, modifiers: [.command, .option]).help("Previous file (⌥⌘↑)")
            Button { step(1) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.borderless).keyboardShortcut(.downArrow, modifiers: [.command, .option]).help("Next file (⌥⌘↓)")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }

    @ViewBuilder private var diffPane: some View {
        VStack(spacing: 0) {
            if let file {
                HStack(spacing: 8) {
                    FileIcon(fileName: (file.path as NSString).lastPathComponent)
                    Text(verbatim: file.path).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    if let diff, !diff.isBinary {
                        Text(verbatim: "+\(diff.added)").foregroundStyle(StudioColor.success)
                        Text(verbatim: "−\(diff.removed)").foregroundStyle(StudioColor.failure)
                    }
                    DiffWrapToggle(wrapping: wrapping, path: file.path)
                }
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 12)
                .frame(height: 30)
                .studioGlassBar()
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).padding(8)
            }
            if let diff {
                if diff.isBinary {
                    Text("A binary file.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DiffLines(diff: diff, colours: colours, wraps: wraps)
                }
            } else {
                Text(file == nil ? "Pick a file to see its diff." : "Loading…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func step(_ by: Int) {
        guard !files.isEmpty else { return }
        let index = files.firstIndex(where: { $0 == file }) ?? -1
        file = files[min(max(index + by, 0), files.count - 1)]
    }

    private func load() async {
        guard let repository = git.repository else { return }
        do {
            files = try await repository.details(of: entry).files
            if file == nil || !files.contains(where: { $0 == file }) { file = files.first }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadDiff() async {
        diff = nil
        colours = [:]
        guard let file, let repository = git.repository else { return }
        do {
            let loaded = try await repository.diff(of: file, in: entry)
            diff = loaded
            colours = Self.colours(of: loaded, path: file.path)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Each line's colours: the diff's new side (context and added lines) and old side (context and removed)
    /// highlighted as text of their own, so a line keeps what the lines around it make it.
    static func colours(of diff: FileDiff, path: String) -> [Int: [SyntaxRun]] {
        let url = URL(filePath: "/" + path)
        var result: [Int: [SyntaxRun]] = [:]
        for side in [DiffLine.Kind.added, .removed] {
            let indices = diff.lines.indices.filter { diff.lines[$0].kind == .context || diff.lines[$0].kind == side }
            let text = indices.map { diff.lines[$0].text }.joined(separator: "\n")
            let lines = SyntaxHighlighter.lines(of: text, url: url)
            for (position, index) in indices.enumerated() where position < lines.count && (side == .added || diff.lines[index].kind == .removed) {
                result[index] = lines[position]
            }
        }
        return result
    }
}
