import CodeEditing
import Environments
import StudioArt
import SwiftUI
import SourceControl

/// The project's branches in the code's side panel, over its changes: the repository shown (a menu when there are
/// several), a filter, then All Branches, HEAD, Stashes, the branches on this Mac and on the server in folders by
/// their slashes, and tags. Choosing one shows its log in the Git tab, which opens for it; double-clicking a branch
/// checks it out, and its menu merges, rebases, renames and deletes. Several branches chosen with ⌘ or ⇧ are
/// deleted together, from the menu or with Delete, after a question that names the unmerged ones.
struct GitBranchesView: View {
    let git: ProjectGit
    /// How many files each repository has changed, by its root.
    let changes: [String: Int]
    /// Brings the Git tab forward.
    let open: () -> Void
    @AppStorage("GitTagsExpanded") private var tagsExpanded = false
    @AppStorage("GitRemotesExpanded") private var remotesExpanded = true
    /// Keeps the branches whose name has it, in a flat list.
    @State private var branchFilter = ""
    /// What the list has chosen: one place shows its log, several branches are there to delete together.
    @State private var selected: Set<Place> = []
    /// The branches chosen to delete, waiting for a yes.
    @State private var deleting: [GitBranch] = []

    /// What the list has chosen.
    enum Place: Hashable { case all, current, branch(String), tag(String), stashes }

    var body: some View {
        VStack(spacing: 0) {
            // The repository is picked beside the project's name (GitBranchMenu), not here too.
            branchFilterField
            list
        }
    }

    /// A name asked for in the Git tab.
    private func ask(_ naming: GitNaming) {
        git.naming = naming
        open()
    }

    /// The place whose log Git shows.
    private var shown: Place {
        if git.showsStashes { return .stashes }
        switch git.logScope {
        case .all: return .all
        case .current: return .current
        case .branch(let name): return git.tags.contains(name) ? .tag(name) : .branch(name)
        }
    }

    /// Shows the log of the one place chosen.
    private func show(_ place: Place) {
        guard place != shown else { return }
        if let root = git.root { git.selectRepository(root) }
        git.showsStashes = place == .stashes
        open()
        switch place {
        case .all: git.logScope = .all
        case .current: git.logScope = .current
        case .branch(let name), .tag(let name): git.logScope = .branch(name)
        case .stashes: break
        }
    }

    /// The branches among the places that can go: not the one checked out.
    private func deletable(_ places: Set<Place>) -> [GitBranch] {
        places.compactMap { place -> GitBranch? in
            guard case .branch(let name) = place, let branch = branch(named: name), !branch.isCurrent, branch.worktree == nil else { return nil }
            return branch
        }
        .sorted { $0.name < $1.name }
    }

    private func delete(_ branches: [GitBranch]) {
        let local = branches.filter { !$0.isRemote }.map(\.name), remote = branches.filter(\.isRemote).map(\.name)
        selected = [shown]
        git.perform(String(localized: "Deleting branches…")) { repository in
            var failed = await repository.deleteBranches(local, force: true)
            failed += await repository.deleteRemoteBranches(remote)
            if !failed.isEmpty { throw HostFailure(failed.map { "\($0.name): \($0.error)" }.joined(separator: "\n")) }
        }
    }

    private var deleteQuestion: String {
        let here = deleting.filter { !$0.isRemote }.count, there = deleting.count - here
        return switch (here, there) {
        case (_, 0): String(localized: "Delete \(here) branches on this Mac?")
        case (0, _): String(localized: "Delete \(there) branches on the server?")
        default: String(localized: "Delete \(here) branches on this Mac and \(there) on the server?")
        }
    }

    private var deleteDetails: String {
        let unmerged = deleting.filter { !$0.isRemote && !$0.isMerged }.map(\.name)
        var lines = deleting.prefix(12).map(\.name)
        if deleting.count > 12 { lines.append("…") }
        if !unmerged.isEmpty { lines += ["", String(localized: "Not merged, their commits will be lost: \(unmerged.joined(separator: ", "))")] }
        if deleting.contains(where: \.isRemote) { lines += ["", String(localized: "Branches on the server are deleted for everyone.")] }
        return lines.joined(separator: "\n")
    }

    private var list: some View {
        List(selection: $selected) {
            Section {
                Label("All Branches", systemImage: "point.3.connected.trianglepath.dotted").tag(Place.all)
                Label {
                    HStack(spacing: 4) {
                        Text("HEAD")
                        if let branch = git.state.branch { Text(verbatim: "(\(branch))").foregroundStyle(.secondary) }
                    }
                } icon: {
                    Image(systemName: "smallcircle.filled.circle").foregroundStyle(StudioColor.accent)
                }
                .tag(Place.current)
                Label {
                    HStack {
                        Text("Stashes")
                        Spacer()
                        if !git.stashes.isEmpty { Text(verbatim: "\(git.stashes.count)").foregroundStyle(.secondary).monospacedDigit() }
                    }
                } icon: {
                    Image(systemName: "tray.full")
                }
                .tag(Place.stashes)
            }
            let local = git.branches.filter { !$0.isRemote }
            let remote = git.branches.filter(\.isRemote)
            let filter = branchFilter.trimmingCharacters(in: .whitespaces)
            if !filter.isEmpty {
                // Searching: every branch with the words, flat, local ones first.
                let found = (local + remote).filter { $0.name.localizedCaseInsensitiveContains(filter) }
                Section("Found (\(found.count))") {
                    ForEach(found) { branch in
                        branchRow(GitBranchNode(id: branch.id, title: branch.name, branch: branch))
                    }
                }
            } else {
                Section {
                    OutlineGroup(GitBranchNode.local(git.branches), children: \.children) { node in
                        branchRow(node)
                    }
                } header: {
                    Text("On This Mac (\(local.count))")
                }
                let remotes = GitBranchNode.remotes(git.branches)
                if !remotes.isEmpty {
                    Section(isExpanded: $remotesExpanded) {
                        OutlineGroup(remotes, children: \.children) { node in
                            branchRow(node)
                        }
                    } header: {
                        Text("On the Server (\(remote.count))")
                    }
                }
            }
            if !git.tags.isEmpty {
                Section(isExpanded: $tagsExpanded) {
                    ForEach(git.tags, id: \.self) { tag in
                        Label { Text(verbatim: tag) } icon: { Image(systemName: "tag").foregroundStyle(.orange) }
                            .tag(Place.tag(tag))
                    }
                } header: {
                    Text("Tags (\(git.tags.count))")
                }
            }
        }
        .onTreeAll { open in
            withAnimation(.snappy) {
                remotesExpanded = open
                tagsExpanded = open
            }
        }
        .onAppear { selected = [shown] }
        .onChange(of: shown) { _, place in
            if selected.count <= 1, selected != [place] { selected = [place] }
        }
        .onChange(of: selected) { _, places in
            if places.count == 1, let place = places.first { show(place) }
        }
        .onDeleteCommand {
            let branches = deletable(selected)
            if !branches.isEmpty { deleting = branches }
        }
        .confirmationDialog(deleteQuestion, isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button(String(localized: "Delete \(deleting.count) Branches"), role: .destructive) { delete(deleting); deleting = [] }
            Button("Cancel", role: .cancel) { deleting = [] }
        } message: {
            Text(verbatim: deleteDetails)
        }
        .contextMenu(forSelectionType: Place.self) { places in
            if let place = places.first, places.count == 1 {
                menu(for: place)
            } else if !places.isEmpty {
                let branches = deletable(places)
                Button(String(localized: "Delete \(branches.count) Branches…"), role: .destructive) { deleting = branches }
                    .disabled(branches.isEmpty)
                let held = places.filter { if case .branch = $0 { true } else { false } }.count - branches.count
                if held > 0 {
                    Text("\(held) can't go: the branch checked out, or one in another worktree")
                }
            }
        } primaryAction: { places in
            // Double-click: check the branch out, as JetBrains does.
            guard places.count == 1, case .branch(let name) = places.first, let branch = branch(named: name), !branch.isCurrent, branch.worktree == nil else { return }
            git.perform(String(localized: "Checking out \(branch.name)…")) { try await $0.checkout(branch) }
        }
    }

    /// The repository Git shows, in one row over the branches: a menu of the project's repositories, each with its
    /// branch, ahead/behind and changed files — a list of them all took half the panel from the branches.
    private var repositoryPicker: some View {
        Menu {
            ForEach(git.roots, id: \.self) { root in
                Button {
                    git.selectRepository(root)
                } label: {
                    let summary = git.summaries[root]
                    let count = changes[root] ?? 0
                    if git.root == root { Image(systemName: "checkmark") }
                    Text(verbatim: (root as NSString).lastPathComponent)
                    Text(verbatim: [summary?.branch, (summary?.ahead ?? 0) > 0 ? "↑\(summary!.ahead)" : nil,
                                    (summary?.behind ?? 0) > 0 ? "↓\(summary!.behind)" : nil,
                                    count > 0 ? String(localized: "\(count) changed") : nil].compactMap { $0 }.joined(separator: "  ·  "))
                }
            }
            Divider()
            if let root = git.root {
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(root, forType: .string)
                }
            }
        } label: {
            HStack(spacing: 0) {
                repositoryRow(git.root ?? "")
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.tertiary).padding(.leading, 4)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .help("The repository Git shows: \(git.roots.count) in the project")
    }

    /// A repository of the project: the one shown marked, its branch, ahead/behind and changed files.
    private func repositoryRow(_ root: String) -> some View {
        let summary = git.summaries[root]
        let count = changes[root] ?? 0
        let isShown = git.root == root
        return HStack(spacing: 6) {
            Image(systemName: isShown ? "shippingbox.fill" : "shippingbox")
                .foregroundStyle(isShown ? StudioColor.accent : .secondary)
                .frame(width: 16)
            Text(verbatim: (root as NSString).lastPathComponent)
                .fontWeight(isShown ? .semibold : .regular)
                .lineLimit(1)
                .layoutPriority(1)
            if let summary {
                HStack(spacing: 4) {
                    Text(verbatim: summary.branch ?? String(localized: "detached HEAD")).lineLimit(1).truncationMode(.middle)
                    if summary.ahead > 0 { Text(verbatim: "↑\(summary.ahead)").foregroundStyle(StudioColor.success) }
                    if summary.behind > 0 { Text(verbatim: "↓\(summary.behind)").foregroundStyle(StudioColor.accent) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if count > 0 {
                Text(verbatim: "\(count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(StudioColor.waiting.opacity(0.2)))
                    .foregroundStyle(StudioColor.waiting)
            }
        }
        .help(Text(verbatim: root))
    }

    /// The local branch that follows a server's branch.
    private func localTracking(_ remote: GitBranch) -> GitBranch? {
        git.branches.first { !$0.isRemote && $0.upstream == remote.name }
    }

    /// Where the repository is now, at the top of the branches: the branch, the server's branch it follows and what
    /// is between them, with every local branch a click away.
    private var branchFilterField: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
            TextField("Find a branch", text: $branchFilter)
                .textFieldStyle(.plain)
            if !branchFilter.isEmpty {
                Button { branchFilter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear")
            }
        }
        .font(.callout)
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    private func branch(named name: String) -> GitBranch? {
        git.branches.first { $0.name == name && !$0.isRemote } ?? git.branches.first { $0.name == name }
    }

    @ViewBuilder private func branchRow(_ node: GitBranchNode) -> some View {
        if let branch = node.branch {
            HStack(spacing: 6) {
                Image(systemName: branch.isCurrent ? "checkmark.circle.fill" : "arrow.triangle.branch")
                    .foregroundStyle(branch.isCurrent ? StudioColor.accent : .secondary)
                    .frame(width: 16)
                Text(verbatim: node.title)
                    .fontWeight(branch.isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let worktree = branch.worktree {
                    Image(systemName: "square.on.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(Text("Checked out in another worktree: \(worktree)"))
                }
                if branch.isRemote {
                    // Already taken to this Mac: a local branch follows it.
                    if let local = localTracking(branch) {
                        Image(systemName: "laptopcomputer")
                            .font(.caption)
                            .foregroundStyle(local.isCurrent ? StudioColor.accent : .secondary)
                            .help(Text("On this Mac as \(local.name)"))
                    }
                } else if branch.upstreamGone {
                    Image(systemName: "cloud.slash").foregroundStyle(StudioColor.failure).help("Its remote branch was deleted")
                } else if let upstream = branch.upstream {
                    Image(systemName: "cloud")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(Text("On the server as \(upstream)"))
                } else {
                    Text("local only")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                        .help("Not on the server yet: Push sends it")
                }
                if branch.ahead > 0 { Text(verbatim: "↑\(branch.ahead)").foregroundStyle(StudioColor.success) }
                if branch.behind > 0 { Text(verbatim: "↓\(branch.behind)").foregroundStyle(StudioColor.accent) }
            }
            .font(.body.monospacedDigit())
            .help(Text(verbatim: "\(branch.name)\n\(branch.subject)\n\(branch.date.formatted(.relative(presentation: .named)))\(branch.isMerged && !branch.isCurrent ? "\n" + String(localized: "merged") : "")"))
            .tag(Place.branch(branch.name))
        } else {
            Label { Text(verbatim: node.title) } icon: {
                Image(systemName: node.id.hasPrefix("remote/") && !node.id.dropFirst("remote/".count).contains("/") ? "cloud" : "folder")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func menu(for place: Place) -> some View {
        switch place {
        case .branch(let name):
            if let branch = branch(named: name) { branchMenu(branch) }
        case .tag(let tag):
            Button("Checkout Tag") { git.perform(String(localized: "Checking out \(tag)…")) { try await $0.checkoutRevision(tag) } }
            Button("New Branch from “\(tag)”…") { ask(GitNaming(kind: .newBranch(from: tag))) }
            Divider()
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(tag, forType: .string)
            }
        case .stashes:
            Button("Stash Changes…") { git.showsStashSheet = true; open() }
        case .all, .current:
            Button("Refresh") { Task { await git.refresh() } }
        }
    }

    @ViewBuilder private func branchMenu(_ branch: GitBranch) -> some View {
        let current = git.state.branch ?? "HEAD"
        if !branch.isCurrent {
            Button("Checkout") { git.perform(String(localized: "Checking out \(branch.name)…")) { try await $0.checkout(branch) } }
                .disabled(branch.worktree != nil)
        }
        Button("New Branch from “\(branch.name)”…") { ask(GitNaming(kind: .newBranch(from: branch.name))) }
        if !branch.isCurrent {
            Divider()
            Button("Rebase “\(current)” onto “\(branch.name)”") { git.perform(String(localized: "Rebasing…")) { try await $0.rebase(onto: branch.name) } }
            Button("Merge “\(branch.name)” into “\(current)”") { git.perform(String(localized: "Merging…")) { try await $0.merge(branch.name) } }
            Button("Interactively Rebase “\(current)” onto “\(branch.name)”…") { git.interactiveBase = branch.name; open() }
        }
        if branch.isCurrent {
            Divider()
            Button("Push…") { git.showsPush = true }
        }
        Divider()
        if !branch.isRemote {
            Button("Rename…") { ask(GitNaming(kind: .rename(branch.name))) }
        }
        Button("Copy Name") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(branch.name, forType: .string)
        }
        if !branch.isCurrent {
            Divider()
            if branch.isRemote {
                Button("Delete on the Remote", role: .destructive) {
                    git.perform(String(localized: "Deleting on the remote…")) { repository in
                        let failed = await repository.deleteRemoteBranches([branch.name])
                        if !failed.isEmpty { throw HostFailure(failed.map { "\($0.name): \($0.error)" }.joined(separator: "\n")) }
                    }
                }
            } else if let worktree = branch.worktree {
                Button("Delete", role: .destructive) {}
                    .disabled(true)
                    .help(Text("Checked out in another worktree: \(worktree)"))
                Button("Show the Worktree in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: worktree) }
            } else {
                Button("Delete", role: .destructive) {
                    git.perform(String(localized: "Deleting…")) { repository in
                        let failed = await repository.deleteBranches([branch.name], force: true)
                        if !failed.isEmpty { throw HostFailure(failed.map { "\($0.name): \($0.error)" }.joined(separator: "\n")) }
                    }
                }
            }
        }
    }
}
