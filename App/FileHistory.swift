import Environments
import StudioArt
import SwiftUI

/// A file's history in git: the commits that changed it on the left, what the chosen one changed on the right,
/// with the file as that commit left it, and a way to bring that version back.
struct FileHistorySheet: View {
    let file: String
    let host: any ProjectHost
    let finish: () -> Void

    @State private var place: GitHistory.Place?
    @State private var commits: [GitHistory.Commit] = []
    @State private var chosen: GitHistory.Commit.ID?
    @State private var diff: FileDiff?
    @State private var version: String?
    @State private var showsVersion = false
    @State private var confirmsRestore = false
    @State private var loading = true
    @State private var errorMessage: String?

    private var commit: GitHistory.Commit? { commits.first { $0.id == chosen } }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "History", subtitle: "\((file as NSString).lastPathComponent) — the commits that changed it")
            Divider()
            HStack(spacing: 0) {
                List(commits, selection: $chosen) { commit in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: commit.subject).lineLimit(2)
                        HStack(spacing: 6) {
                            Text(verbatim: commit.short).font(.caption.monospaced())
                            Text(verbatim: commit.author)
                            if let date = commit.date { Text(date, format: .relative(presentation: .named)) }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .tag(commit.id)
                }
                .listStyle(.sidebar)
                .frame(width: 300)
                .overlay {
                    if loading { ProgressView() } else if commits.isEmpty && errorMessage == nil {
                        Text("No commits changed this file.").foregroundStyle(.secondary)
                    }
                }
                Divider()
                VStack(spacing: 0) {
                    if let commit {
                        HStack(spacing: 8) {
                            Text(verbatim: commit.path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            if let diff, !diff.isBinary {
                                Text(verbatim: "+\(diff.added)").foregroundStyle(StudioColor.success)
                                Text(verbatim: "−\(diff.removed)").foregroundStyle(StudioColor.failure)
                            }
                            Spacer()
                            Button("Show This Version", systemImage: "doc.text") { Task { await showVersion(commit) } }
                            Button("Restore This Version…", systemImage: "clock.arrow.circlepath") { confirmsRestore = true }
                        }
                        .controlSize(.small)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        Divider()
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array((diff?.lines ?? []).enumerated()), id: \.offset) { _, line in
                                    DiffRow(line: line, runs: nil)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    } else {
                        Text("Pick a commit to see what it changed.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            Divider()
            HStack {
                if let errorMessage {
                    Text(verbatim: errorMessage).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(3).textSelection(.enabled)
                }
                Spacer()
                Button("Close", action: finish).keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 960, height: 620)
        .task { await load() }
        .onChange(of: chosen) { Task { await loadDiff() } }
        .sheet(isPresented: $showsVersion) {
            VStack(spacing: 0) {
                SheetHeader(title: "This Version", subtitle: commit.map { "\($0.short) · \($0.subject)" } ?? "")
                Divider()
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: version ?? "").font(.callout.monospaced()).textSelection(.enabled).padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                HStack { Spacer(); Button("Close") { showsVersion = false }.keyboardShortcut(.cancelAction) }.padding(12)
            }
            .frame(width: 820, height: 600)
        }
        .confirmationDialog("Restore the file as it was in \(commit?.short ?? "")?", isPresented: $confirmsRestore) {
            Button("Restore") { if let commit { Task { await restore(commit) } } }
        } message: {
            Text("The working copy’s file is replaced; the change shows in Changes, where it can be undone.")
        }
    }

    private func load() async {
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
        guard let place, let commit else { return }
        diff = nil
        do { diff = try await GitHistory.diff(of: commit, in: place, on: host) } catch { errorMessage = error.localizedDescription }
    }

    private func showVersion(_ commit: GitHistory.Commit) async {
        guard let place else { return }
        do {
            version = try await GitHistory.contents(at: commit, in: place, on: host)
            showsVersion = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func restore(_ commit: GitHistory.Commit) async {
        guard let place else { return }
        do {
            try await GitHistory.restore(commit, in: place, on: host)
            finish()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
