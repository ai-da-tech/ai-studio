import Environments
import StudioArt
import SwiftUI

/// Git in the code's side panel, as VS Code's Source Control and IntelliJ's Commit window have it: the changed
/// files with their boxes and the commit under them, then the branches. A changed file opens its diff as a tab
/// beside the files; the log is a tab too, opened from here or with ⌘9. The code and Git are one screen (the user,
/// 2026-12-13): switching the panel between Files and Git never changes what the middle shows.
struct GitSideView: View {
    let git: ProjectGit
    let changes: ProjectChanges
    /// How many files each repository has changed, by its root.
    let changeCounts: [String: Int]
    let showHistory: () -> Void

    var body: some View {
        Group {
            if git.roots.isEmpty {
                Text("The project has no repositories yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RememberedVSplit(storageKey: "GitSideBranchesShare", minTop: 180, minBottom: 120, defaultFraction: 0.4) {
                    ChangesPanel(changes: changes, commit: { git.showCommit(in: $0) }, summaries: git.summaries, git: git)
                        .padding(.top, 8)
                } bottom: {
                    VStack(spacing: 0) {
                        branchesHeader
                        GitBranchesView(git: git, changes: changeCounts, open: showHistory)
                    }
                }
            }
        }
        .task {
            await git.refresh()
            await git.refreshSummaries()
        }
    }

    private var branchesHeader: some View {
        HStack {
            Text("Branches")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                showHistory()
            } label: {
                Label("Log", systemImage: "point.3.connected.trianglepath.dotted")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("The log of commits, as a tab beside the files (⌘9)")
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}
