import Environments
import StudioArt
import SwiftUI

/// Git in the code's side panel: the branches. The log of what is chosen there — the uncommitted changes first,
/// as a commit to be, with their files, the commit and each file's diff — with Fetch, Update, Push and Commit in its
/// bar, stands in the code's place; one place for each, nothing on both sides.
struct GitSideView: View {
    let git: ProjectGit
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
                GitBranchesView(git: git, changes: changeCounts, open: showHistory)
            }
        }
        .task {
            await git.refresh()
            await git.refreshSummaries()
        }
    }
}
