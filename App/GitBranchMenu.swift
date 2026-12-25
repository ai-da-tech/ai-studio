import Environments
import StudioArt
import SwiftUI
import SourceControl

/// The repository and branch Git works on, beside the project's name, as JetBrains' branch widget: the repository is
/// the open file's (or the one picked here), its menu switches branches and fetches, updates, pushes and commits.
/// The log and the branches are Git's tab in the bottom panel (⌘9). One screen for the code and Git (the user,
/// 2026-12-13).
struct GitBranchMenu: View {
    let git: ProjectGit
    let showLog: () -> Void

    var body: some View {
        Menu {
            if git.roots.count > 1 {
                Section("Repository") {
                    Button {
                        git.resumeFollowingFiles()
                    } label: {
                        if git.followsFiles { Image(systemName: "checkmark") }
                        Text("Follow Active File")
                    }
                    ForEach(git.roots, id: \.self) { root in
                        Button {
                            git.selectRepository(root)
                        } label: {
                            if !git.followsFiles && git.root == root { Image(systemName: "checkmark") }
                            Text(verbatim: (root as NSString).lastPathComponent)
                            if let branch = git.summaries[root]?.branch { Text(verbatim: branch) }
                        }
                    }
                }
            }
            Section("Branches") {
                ForEach(git.branches.filter { !$0.isRemote }) { branch in
                    Button {
                        if let root = git.root { git.selectRepository(root) }
                        guard !branch.isCurrent else { return }
                        git.perform(String(localized: "Checking out \(branch.name)…")) { try await $0.checkout(branch) }
                    } label: {
                        if branch.isCurrent { Image(systemName: "checkmark") }
                        Text(verbatim: branch.name)
                    }
                }
            }
            Divider()
            Button("Fetch", systemImage: "arrow.down.circle") { git.perform(String(localized: "Fetching…")) { try await $0.fetch() } }
            Button("Update", systemImage: "arrow.triangle.2.circlepath") { git.perform(String(localized: "Updating…")) { try await $0.update() } }
                .disabled(!git.state.conflicts.isEmpty || git.state.operation != nil)
            Button("Push…", systemImage: "arrow.up.circle") { git.showsPush = true }
                .disabled(git.state.operation != nil)
            Button("Commit…", systemImage: "checkmark.seal") { git.showsCommit = true }
            Divider()
            Button("Git Log", systemImage: "point.3.connected.trianglepath.dotted", action: showLog)
        } label: {
            label
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Git repository and branch. Open history with ⌘9.")
        .task {
            await git.refresh()
            await git.refreshSummaries()
        }
    }

    private var label: some View {
        let root = git.root ?? ""
        let summary = git.summaries[root]
        return HStack(spacing: 5) {
            if git.busy != nil {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(StudioColor.accent)
            }
            if git.roots.count > 1 {
                Text(verbatim: (root as NSString).lastPathComponent).fontWeight(.semibold)
                Text(verbatim: "·").foregroundStyle(.tertiary)
            }
            Text(verbatim: summary?.branch ?? git.state.branch ?? "—").truncationMode(.middle)
            if let summary, summary.ahead > 0 { Text(verbatim: "↑\(summary.ahead)").foregroundStyle(StudioColor.success) }
            if let summary, summary.behind > 0 { Text(verbatim: "↓\(summary.behind)").foregroundStyle(StudioColor.accent) }
            Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.tertiary)
        }
        .font(.callout)
        .lineLimit(1)
        .monospacedDigit()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }
}
