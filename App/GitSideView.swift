import Environments
import StudioArt
import SwiftUI

/// Git in the code's side panel: the branches over the changed files with the commit under them, a divider between
/// them to drag. The log of what is chosen in the branches, with Fetch, Update, Push and Commit in its bar, is the
/// Git tab beside the files — one place for each, nothing on both sides.
struct GitSideView: View {
    let git: ProjectGit
    let changes: ProjectChanges
    /// How many files each repository has changed, by its root.
    let changeCounts: [String: Int]
    let showHistory: () -> Void

    var body: some View {
        Group {
            if git.roots.isEmpty {
                changesPanel
            } else {
                RememberedVSplit(storageKey: "GitSideChangesShare", minTop: 160, minBottom: 120, defaultFraction: 0.4) {
                    GitBranchesView(git: git, changes: changeCounts, open: showHistory)
                } bottom: {
                    changesPanel
                }
            }
        }
        .task {
            await git.refresh()
            await git.refreshSummaries()
        }
    }

    private var changesPanel: some View {
        ChangesPanel(changes: changes, commit: { git.showCommit(in: $0) }, summaries: git.summaries, git: git)
    }
}
