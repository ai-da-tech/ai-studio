import Environments
import StudioArt
import SwiftUI

/// Git in the code's side panel, as an editor has it: the branch the repository is on and where it stands against
/// the server, with Switch; Fetch, Update and Push; the changed files with the commit under them. The history —
/// the log, branches, tags, stashes and everything done with them — opens as a tab beside the files.
struct GitSideView: View {
    let git: ProjectGit
    let changes: ProjectChanges
    let showHistory: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if !git.roots.isEmpty {
                branchCard
                actions
                if let error = git.error {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
                        Text(verbatim: error).font(.caption).lineLimit(4).textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button { git.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                    }
                    .padding(8)
                    .background(StudioColor.failure.opacity(0.08))
                }
                Rectangle().fill(StudioColor.hairline).frame(height: 1).padding(.top, 8)
            }
            ChangesPanel(changes: changes, commit: { git.showCommit(in: $0) }, summaries: git.summaries, git: git)
        }
        .task {
            await git.refresh()
            await git.refreshSummaries()
        }
    }

    private var currentBranch: GitBranch? { git.branches.first(where: \.isCurrent) }

    /// The repository's branch, where it stands, and Switch.
    private var branchCard: some View {
        let current = currentBranch
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(current == nil && git.state.branch == nil ? StudioColor.waiting : StudioColor.accent)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if git.roots.count > 1 {
                        Menu {
                            ForEach(git.roots, id: \.self) { root in
                                Button((root as NSString).lastPathComponent) { git.root = root }
                            }
                        } label: {
                            Text(verbatim: ((git.root ?? "") as NSString).lastPathComponent + " ·")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .foregroundStyle(.secondary)
                        .help("The repository Git shows here")
                    }
                    Text(verbatim: git.state.branch ?? String(localized: "detached HEAD"))
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Text(verbatim: Self.note(current))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Menu {
                ForEach(git.branches.filter { !$0.isRemote && !$0.isCurrent }.sorted { $0.date > $1.date }.prefix(15)) { branch in
                    Button(branch.name) { git.perform(String(localized: "Checking out \(branch.name)…")) { try await $0.checkout(branch) } }
                }
                Divider()
                Button("All Branches…", action: showHistory)
            } label: {
                Text("Switch")
            }
            .menuStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .help("Check out another local branch, the latest first")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.6)))
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    /// Fetch, Update, Push and the history.
    private var actions: some View {
        HStack(spacing: 2) {
            Button { git.perform(String(localized: "Fetching…")) { try await $0.fetch() } } label: {
                Image(systemName: "arrow.down.circle")
            }
            .help("Fetch every remote and forget the branches they deleted")
            Button { git.perform(String(localized: "Updating…")) { try await $0.update() } } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .help("Update Project: rebase the branch on its upstream, local changes put aside and back")
            Button { git.showsPush = true } label: {
                Label(currentBranch.map { $0.ahead > 0 ? String(localized: "Push \($0.ahead)") : String(localized: "Push") } ?? String(localized: "Push"),
                      systemImage: "arrow.up.circle")
                    .labelStyle(.titleAndIcon)
            }
            .help("Push: see the commits that go and send them")
            .disabled(git.state.operation != nil)
            if let busy = git.busy {
                ProgressView().controlSize(.mini).padding(.leading, 4)
                Text(verbatim: busy).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: showHistory) {
                Label("History", systemImage: "clock.arrow.circlepath").labelStyle(.titleAndIcon)
            }
            .help("The log, branches, tags and stashes, in a tab (⌘9)")
        }
        .buttonStyle(.accessoryBar)
        .disabled(git.busy != nil)
        .padding(.horizontal, 8)
        .padding(.top, 6)
    }

    /// Where a branch stands against the server, in words.
    static func note(_ branch: GitBranch?) -> String {
        guard let branch else { return String(localized: "Not on a branch: commits made here belong to none") }
        if branch.upstreamGone { return String(localized: "Its branch on the server was deleted") }
        guard let upstream = branch.upstream else { return String(localized: "Only on this Mac: Push puts it on the server") }
        var parts: [String] = []
        if branch.ahead > 0 { parts.append(String(localized: "\(branch.ahead) to push")) }
        if branch.behind > 0 { parts.append(String(localized: "\(branch.behind) to pull")) }
        return String(localized: "Follows \(upstream)") + " · " + (parts.isEmpty ? String(localized: "up to date") : parts.joined(separator: ", "))
    }
}
