import Environments
import StudioArt
import SwiftUI
import SourceControl

/// JetBrains' Push dialog: where the branch goes, the commits that go with it, and force with lease when the
/// history was rewritten.
struct PushSheet: View {
    let git: ProjectGit
    let done: () -> Void
    @State private var target: GitPushTarget?
    @State private var remotes: [String] = []
    @State private var commits: [GitLogEntry] = []
    @State private var force = false
    @State private var tags = false
    @State private var loading = true
    @State private var error: String?
    /// The repository this window was opened on: Push goes from it, whichever the page shows by then.
    @State private var root: String?

    private var repository: GitRepository? { root.flatMap { git.repository(at: $0) } }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Push", subtitle: "The commits the remote hasn’t, and where they go")
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let target {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                        Text(verbatim: target.branch).fontWeight(.medium)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        if remotes.count > 1 {
                            Picker("Remote", selection: Binding(get: { target.remote }, set: { self.target?.remote = $0 })) {
                                ForEach(remotes, id: \.self) { Text(verbatim: $0).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        } else {
                            Text(verbatim: target.remote)
                        }
                        Text(verbatim: "/")
                        TextField("Branch", text: Binding(get: { target.remoteBranch }, set: { self.target?.remoteBranch = $0 }))
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 240)
                        if !target.tracks {
                            Text("new — the branch will track it").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    List(commits) { entry in
                        HStack(spacing: 8) {
                            Text(verbatim: entry.short).font(.code(-2)).foregroundStyle(.secondary)
                            Text(verbatim: entry.subject).lineLimit(1)
                            Spacer()
                            Text(verbatim: entry.author).font(.caption).foregroundStyle(.secondary)
                            Text(entry.date, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: false))
                    .overlay {
                        if !loading && commits.isEmpty {
                            Text("Nothing to push: the remote branch has every commit.").foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Force push — replace the remote branch, only if nobody pushed to it since the last fetch", isOn: $force)
                    Toggle("Push tags on these commits", isOn: $tags)
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("Nothing can be pushed from here: a detached HEAD or a repository without remotes.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let error {
                    Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled).lineLimit(5)
                }
            }
            .padding(16)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: done).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button(force ? "Force Push" : "Push") {
                    guard let target else { return }
                    let force = force, tags = tags
                    done()
                    git.perform(String(localized: "Pushing…"), in: root) { try await $0.push(to: target, force: force, tags: tags) }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(target == nil || target?.remoteBranch.trimmingCharacters(in: .whitespaces).isEmpty == true || (commits.isEmpty && !force && target?.tracks == true))
            }
            .padding(12)
        }
        .frame(width: 640, height: 460)
        .task { await load() }
        .task(id: target?.remote) { await loadCommits() }
    }

    private func load() async {
        defer { loading = false }
        root = git.root
        // A repository out of reach is an error said, not "nothing can be pushed".
        guard let repository else {
            error = String(localized: "The repository can’t be reached: nothing can be pushed.")
            return
        }
        do {
            remotes = try await repository.remotes()
            target = try await repository.pushTarget()
            // A feature branch rebased on the default one has diverged from its remote copy: only a force push
            // sends it, so that is chosen already. Never for the default branch itself.
            let base = git.defaultBranch.map { $0.hasPrefix("origin/") ? String($0.dropFirst("origin/".count)) : $0 }
            if let branch = git.branches.first(where: \.isCurrent), branch.ahead > 0, branch.behind > 0, branch.name != base {
                force = true
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadCommits() async {
        guard let target, let repository else { return }
        do { commits = try await repository.outgoing(to: target) } catch { self.error = error.localizedDescription }
    }
}
