import Environments
import StudioArt
import SwiftUI

/// The side panel's last line, under the files and their changes: the repository Git follows — the one of the file
/// in front, picked in the tree, or chosen from this line's menu — with its branch and ahead/behind, and History,
/// the log as a tab beside the files (⌘9). One screen for the code and Git: nothing to switch (the user, 2026-12-13).
struct GitStatusLine: View {
    let git: ProjectGit
    let showHistory: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if git.roots.count > 1 {
                Menu {
                    ForEach(git.roots, id: \.self) { root in
                        Button {
                            git.root = root
                        } label: {
                            if git.root == root { Image(systemName: "checkmark") }
                            Text(verbatim: (root as NSString).lastPathComponent)
                        }
                    }
                } label: {
                    repository
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("The repository Git shows: the open file’s, or pick another")
            } else {
                repository
            }
            Spacer(minLength: 4)
            if let busy = git.busy {
                ProgressView().controlSize(.mini).help(Text(verbatim: busy))
            }
            Button {
                showHistory()
            } label: {
                Label("History", systemImage: "clock.arrow.circlepath")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("The repository’s history: branches and commits, as a tab beside the files (⌘9)")
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .task {
            await git.refresh()
            await git.refreshSummaries()
        }
    }

    private var repository: some View {
        let root = git.root ?? ""
        let summary = git.summaries[root]
        return HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(StudioColor.accent)
            if git.roots.count > 1 {
                Text(verbatim: (root as NSString).lastPathComponent).fontWeight(.semibold).lineLimit(1)
            }
            Text(verbatim: summary?.branch ?? git.state.branch ?? "—").lineLimit(1).truncationMode(.middle)
            if let summary, summary.ahead > 0 { Text(verbatim: "↑\(summary.ahead)").foregroundStyle(StudioColor.success) }
            if let summary, summary.behind > 0 { Text(verbatim: "↓\(summary.behind)").foregroundStyle(StudioColor.accent) }
            if git.roots.count > 1 {
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .monospacedDigit()
    }
}
