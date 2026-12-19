import CodeEditing
import Environments
import StudioArt
import SwiftUI

/// A file's history opened from the project tree: the same view as in the editor, in a sheet.
struct FileHistorySheet: View {
    let file: String
    let host: any ProjectHost
    let finish: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "History", subtitle: "\((file as NSString).lastPathComponent) — the commits that changed it")
            Divider()
            FileHistoryView(file: file, host: host, restored: finish)
            Divider()
            HStack { Spacer(); Button("Close", action: finish).keyboardShortcut(.cancelAction) }.padding(12)
        }
        .frame(minWidth: 1000, idealWidth: 1200, minHeight: 620, idealHeight: 780)
    }
}

/// A file's history in git, in place of the file in the editor: the commits that changed it on the left; on the
/// right what the chosen one changed — its changes alone, or the whole file as that commit left it with the
/// changes marked — coloured as the editor colours the language, and a way to bring that version back.
struct FileHistoryView: View {
    enum Shown: String { case changes, wholeFile }

    let file: String
    let host: any ProjectHost
    /// After a version was brought back.
    var restored: () -> Void = {}

    @AppStorage("FileHistoryShows") private var shown = Shown.changes
    @AppStorage("FileHistoryListWidth") private var listShare = 0.26
    @State private var place: GitHistory.Place?
    @State private var commits: [GitHistory.Commit] = []
    @State private var chosen: GitHistory.Commit.ID?
    @State private var diff: FileDiff?
    @State private var colours: [Int: [SyntaxRun]] = [:]
    @State private var confirmsRestore = false
    @State private var loading = true
    @State private var errorMessage: String?
    private let wrapping = DiffWrapping()

    private var commit: GitHistory.Commit? { commits.first { $0.id == chosen } }

    private struct Key: Equatable {
        let commit: GitHistory.Commit.ID?
        let shown: Shown
    }

    var body: some View {
        RememberedSplit(storageKey: "FileHistoryDiffShare", minLeading: 220, minTrailing: 420, defaultFraction: 0.74) {
            list
        } trailing: {
            detail
        }
        .task(id: file) { await load() }
        .task(id: Key(commit: chosen, shown: shown)) { await loadDiff() }
        .confirmationDialog("Restore the file as it was in \(commit?.short ?? "")?", isPresented: $confirmsRestore) {
            Button("Restore") { if let commit { Task { await restore(commit) } } }
        } message: {
            Text("The working copy’s file is replaced; the change shows in Changes, where it can be undone.")
        }
    }

    private var list: some View {
        List(commits, selection: $chosen) { commit in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: commit.subject).lineLimit(2)
                HStack(spacing: 6) {
                    Text(verbatim: commit.short).font(.code(-2))
                    Text(verbatim: commit.author).lineLimit(1)
                    if let date = commit.date { Text(date, format: .relative(presentation: .named)) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if commit.path != commits.first?.path {
                    Text(verbatim: commit.path).font(.code(-2.5)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.vertical, 2)
            .tag(commit.id)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .overlay {
            if loading {
                ProgressView()
            } else if commits.isEmpty {
                Text(errorMessage ?? String(localized: "No commits changed this file.")).foregroundStyle(.secondary).padding()
            }
        }
    }

    @ViewBuilder private var detail: some View {
        VStack(spacing: 0) {
            if let commit {
                HStack(spacing: 8) {
                    Picker("Show", selection: $shown) {
                        Text("Changes").tag(Shown.changes)
                        Text("Whole File").tag(Shown.wholeFile)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    if let diff, !diff.isBinary {
                        Text(verbatim: "+\(diff.added)").foregroundStyle(StudioColor.success)
                        Text(verbatim: "−\(diff.removed)").foregroundStyle(StudioColor.failure)
                    }
                    Text(verbatim: "\(commit.short) · \(commit.author)").foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    DiffWrapToggle(wrapping: wrapping, path: commit.path)
                    Button("Restore This Version…", systemImage: "clock.arrow.circlepath") { confirmsRestore = true }
                        .controlSize(.small)
                }
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 12)
                .frame(height: 32)
                .studioGlassBar()
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                if let diff {
                    if diff.isBinary {
                        Text("A binary file.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        DiffLines(diff: diff, colours: colours, wraps: wrapping.wraps(commit.path))
                    }
                } else {
                    Text(errorMessage ?? String(localized: "Loading…"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                Text("Pick a commit to see what it changed.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let place = try await GitHistory.place(of: file, on: host)
            self.place = place
            commits = try await GitHistory.log(of: place, on: host)
            chosen = commits.first?.id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadDiff() async {
        diff = nil
        colours = [:]
        guard let place, let commit else { return }
        do {
            let loaded = try await GitHistory.diff(of: commit, in: place, on: host, wholeFile: shown == .wholeFile)
            guard !Task.isCancelled else { return }
            // The whole file reads without the hunk line that opens it.
            let shownDiff = shown == .wholeFile ? FileDiff(lines: loaded.lines.filter { $0.kind != .hunk }, isBinary: loaded.isBinary) : loaded
            diff = shownDiff
            colours = GitCommitReview.colours(of: shownDiff, path: commit.path)
            errorMessage = nil
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func restore(_ commit: GitHistory.Commit) async {
        guard let place else { return }
        do {
            try await GitHistory.restore(commit, in: place, on: host)
            restored()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
