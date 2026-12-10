import CodeEditing
import Environments
import StudioArt
import SwiftUI

/// The project's Git history, a tab beside the code's files, after JetBrains' Git log: the branches (local and each
/// remote's, in folders by their slashes, tags and stashes), the log of what is chosen there with its graph, the
/// chosen commit beside it; Commit, Fetch, Update and Push in the bar above. The code's side panel has Git's
/// everyday part — the branch, the changes and the commit (GitSideView).
struct GitPanel: View {
    let git: ProjectGit
    /// How many files each repository has changed, by its root.
    var changes: [String: Int] = [:]
    /// Starts a task for the agents with a title and what it is about; nil in AI Studio Code, which has no agents.
    let askAgents: ((String, String) -> Void)?
    @State private var search = ""
    @State private var showsStashes = false
    @State private var showsCleanUp = false
    @State private var interactiveBase: String?
    @State private var conflictPath: String?
    @State private var naming: Naming?
    @State private var showsStash = false
    @State private var showsBranchAcross = false
    @AppStorage("GitTagsExpanded") private var tagsExpanded = false
    @AppStorage("GitRemotesExpanded") private var remotesExpanded = true
    /// Keeps the branches whose name has it, in a flat list.
    @State private var branchFilter = ""

    /// What the sidebar has chosen.
    enum Place: Hashable { case all, current, branch(String), tag(String), stashes }

    struct Naming: Identifiable {
        enum Kind { case newBranch(from: String?), rename(String), fromStash(GitStash) }
        let kind: Kind
        var id: String {
            switch kind {
            case .newBranch(let from): "new-\(from ?? "")"
            case .rename(let name): "rename-\(name)"
            case .fromStash(let stash): "stash-\(stash.hash)"
            }
        }
    }

    @AppStorage(EditorSettings.Key.filesOnRight) private var filesOnRight = true
    /// The branches' panel put away, for the log's width.
    @AppStorage("GitBranchesHidden") private var branchesHidden = false

    var body: some View {
        VStack(spacing: 0) {
            // The History tab beside the code's files: its own bar — branch, search, actions — and the branches on
            // the side away from the code's panel, as JetBrains' Git log has them (docs/DESIGN.md).
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            banners
            if filesOnRight {
                RememberedSplit(storageKey: "GitBranchesFraction", minLeading: 180, minTrailing: 480, defaultFraction: 0.8, hidesLeading: branchesHidden) {
                    branches
                } trailing: {
                    log
                }
            } else {
                RememberedSplit(storageKey: "GitBranchesFractionRight", minLeading: 480, minTrailing: 180, defaultFraction: 0.2, hidesTrailing: branchesHidden) {
                    log
                } trailing: {
                    branches
                }
            }
        }
        .task {
            await git.refresh()
            await git.refreshSummaries()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await git.refresh()
                await git.refreshSummaries()
            }
        }
        #if DEBUG
        // `-StudioGitPush YES` and `-StudioGitCommitWindow YES` open Push and Commit, for screenshots.
        .onChange(of: git.log.isEmpty) {
            guard !git.log.isEmpty else { return }
            if UserDefaults.standard.bool(forKey: "StudioGitPush") { git.showsPush = true }
            if UserDefaults.standard.bool(forKey: "StudioGitCommitWindow") { git.showsCommit = true }
            // `-StudioBranchAcross <name>` opens Branch in Repositories with the name.
            if UserDefaults.standard.string(forKey: "StudioBranchAcross") != nil { showsBranchAcross = true }
        }
        #endif
        .sheet(isPresented: $showsBranchAcross) { BranchAcrossSheet(git: git) { showsBranchAcross = false } }
        .sheet(isPresented: $showsStash) { StashChangesSheet(git: git) { showsStash = false } }
        .sheet(isPresented: $showsCleanUp) { CleanUpSheet(git: git) { showsCleanUp = false } }
        .sheet(item: Binding(get: { interactiveBase.map(Identified.init) }, set: { interactiveBase = $0?.value })) { base in
            InteractiveRebaseSheet(git: git, base: base.value) { interactiveBase = nil }
        }
        .sheet(item: Binding(get: { conflictPath.map(Identified.init) }, set: { conflictPath = $0?.value })) { path in
            ConflictSheet(git: git, path: path.value) { conflictPath = nil }
        }
        .sheet(item: $naming) { naming in
            NameSheet(naming: naming) { name in
                self.naming = nil
                guard let name else { return }
                switch naming.kind {
                case .newBranch(let from): git.perform(String(localized: "Creating \(name)…")) { try await $0.newBranch(name, from: from) }
                case .rename(let old): git.perform(String(localized: "Renaming \(old)…")) { try await $0.rename(old, to: name) }
                case .fromStash(let stash): git.perform(String(localized: "Creating \(name)…")) { try await $0.branch(name, from: stash) }
                }
            }
        }
    }

    @ViewBuilder private var banners: some View {
        if let error = git.error {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
                Text(verbatim: error).font(.callout).textSelection(.enabled).lineLimit(4)
                Spacer()
                Button { git.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            .padding(8)
            .background(StudioColor.failure.opacity(0.08))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
        }
        if let operation = git.state.operation {
            OperationBanner(git: git, operation: operation, open: { conflictPath = $0 }, askAgents: askAgents.map { askAgents in {
                let files = git.state.conflicts.map { "- `\($0)`" }.joined(separator: "\n")
                askAgents(String(localized: "Resolve the \(operation.title) conflicts"),
                          String(localized: "Git stopped a \(operation.title) on conflicts in \(git.root ?? ""). Settle them keeping what each side meant, mark each file resolved with git add, and don't continue or abort the \(operation.title) — I do that.\n\n\(files)"))
            } })
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
        }
    }

    @ViewBuilder private var log: some View {
        if showsStashes {
            GitStashView(git: git, search: search, branch: { naming = Naming(kind: .fromStash($0)) }, stashChanges: { showsStash = true })
        } else {
            GitLogView(git: git, search: search,
                       newBranch: { naming = Naming(kind: .newBranch(from: $0)) },
                       rebaseInteractively: { interactiveBase = $0 })
        }
    }

    private var branches: some View {
        NavigatorPanel(title: "Branches", symbol: "arrow.triangle.branch") {
            // The branch the repository is on and Switch are in the code's side panel, Git (GitSideView).
            VStack(spacing: 0) {
                if git.roots.count > 1 { repositoryPicker }
                branchFilterField
                sidebar
            }
        }
    }

    // MARK: Bar

    /// The branch, the search through the log, and the actions.
    private var bar: some View {
        HStack(spacing: 10) {
            Button { branchesHidden.toggle() } label: { Image(systemName: filesOnRight ? "sidebar.left" : "sidebar.right") }
                .buttonStyle(.borderless)
                .foregroundStyle(branchesHidden ? .secondary : StudioColor.accent)
                .help(branchesHidden ? "Show the branches" : "Hide the branches")
                .accessibilityLabel(branchesHidden ? "Show the branches" : "Hide the branches")
            branchLabel
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                TextField(showsStashes ? "Stash message" : "Message, author, hash", text: $search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Clear")
                }
            }
            .font(.callout)
            .padding(.horizontal, 7)
            .frame(width: 220, height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            actions
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    /// The repository (when there are several), the branch and how far it is from its upstream.
    private var branchLabel: some View {
        HStack(spacing: 5) {
            if git.roots.count > 1, let root = git.root {
                Image(systemName: "shippingbox").foregroundStyle(StudioColor.accent)
                Text(verbatim: (root as NSString).lastPathComponent).fontWeight(.semibold)
                Text(verbatim: "·").foregroundStyle(.tertiary)
            }
            Image(systemName: "arrow.triangle.branch").foregroundStyle(StudioColor.accent)
            Text(verbatim: git.state.branch ?? (git.branches.isEmpty ? "" : String(localized: "detached HEAD"))).fontWeight(.semibold)
            if let current = currentBranch {
                if current.ahead > 0 { Text(verbatim: "↑\(current.ahead)").foregroundStyle(StudioColor.success) }
                if current.behind > 0 { Text(verbatim: "↓\(current.behind)").foregroundStyle(StudioColor.accent) }
            }
        }
        .font(.callout.monospacedDigit())
    }

    /// What is going on, then Fetch, Update, Push, the rest in a menu, and Commit.
    private var actions: some View {
        HStack(spacing: 8) {
            if let busy = git.busy {
                ProgressView().controlSize(.small)
                Text(verbatim: busy).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 2) {
                Button { git.perform(String(localized: "Fetching…")) { try await $0.fetch() } } label: {
                    Label("Fetch", systemImage: "arrow.down.circle")
                }
                .help("Fetch every remote and forget the branches they deleted")
                Button { git.perform(String(localized: "Updating…")) { try await $0.update() } } label: {
                    Label("Update", systemImage: "arrow.triangle.2.circlepath")
                }
                .help("Update Project: rebase the branch on its upstream, local changes put aside and back")
                Button { git.showsPush = true } label: {
                    Label(currentBranch.map { $0.ahead > 0 ? String(localized: "Push \($0.ahead)") : String(localized: "Push") } ?? String(localized: "Push"),
                          systemImage: "arrow.up.circle")
                }
                .help("Push: see the commits that go and send them")
                .disabled(git.state.operation != nil)
            }
            .labelStyle(.titleAndIcon)
            .buttonStyle(.accessoryBar)
            Menu {
                if git.roots.count > 1 {
                    Button("Fetch All Repositories", systemImage: "arrow.down.circle") {
                        git.performAll({ String(localized: "Fetching \($0) of \($1)…") }) { try await $0.fetch() }
                    }
                    Button("Branch in Repositories…", systemImage: "arrow.triangle.branch") { showsBranchAcross = true }
                    Button("Update All Repositories", systemImage: "arrow.triangle.2.circlepath") {
                        // A repository on a detached HEAD or a branch tracking nothing has nothing to update from.
                        git.performAll({ String(localized: "Updating \($0) of \($1)…") }, skips: { $0?.branch == nil || $0?.hasUpstream == false }) {
                            try await $0.update()
                        }
                    }
                    Divider()
                }
                Button("Stash Changes…", systemImage: "tray.and.arrow.down") { showsStash = true }
                Button("Interactive Rebase…", systemImage: "list.number") { interactiveBase = git.defaultBranch ?? "" }
                Button(git.removable.isEmpty ? "Clean Up Branches…" : "Clean Up \(git.removable.count) Branches…", systemImage: "trash") { showsCleanUp = true }
                    .disabled(git.removable.isEmpty)
                Divider()
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await git.refresh() } }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More: Stash, Interactive Rebase, Clean Up, Refresh")
            Button { git.showsCommit = true } label: { Label("Commit…", systemImage: "checkmark.seal") }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("k", modifiers: [.command, .option])
                .help("Commit: choose the files and hunks and write the message (⌥⌘K)")
                .disabled(git.state.operation != nil && git.state.operation != .merge)
        }
        .buttonStyle(.borderless)
        .disabled(git.busy != nil)
    }

    private var currentBranch: GitBranch? { git.branches.first(where: \.isCurrent) }

    // MARK: Sidebar

    private var place: Binding<Place?> {
        Binding {
            if showsStashes { return .stashes }
            switch git.logScope {
            case .all: return .all
            case .current: return .current
            case .branch(let name): return git.tags.contains(name) ? .tag(name) : .branch(name)
            }
        } set: { place in
            guard let place else { return }
            showsStashes = place == .stashes
            switch place {
            case .all: git.logScope = .all
            case .current: git.logScope = .current
            case .branch(let name), .tag(let name): git.logScope = .branch(name)
            case .stashes: break
            }
        }
    }

    private var sidebar: some View {
        List(selection: place) {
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
        .contextMenu(forSelectionType: Place.self) { places in
            if let place = places.first, places.count == 1 { menu(for: place) }
        } primaryAction: { places in
            // Double-click: check the branch out, as JetBrains does.
            guard places.count == 1, case .branch(let name) = places.first, let branch = branch(named: name), !branch.isCurrent else { return }
            git.perform(String(localized: "Checking out \(branch.name)…")) { try await $0.checkout(branch) }
        }
    }

    /// The repository Git shows, in one row over the branches: a menu of the project's repositories, each with its
    /// branch, ahead/behind and changed files — a list of them all took half the panel from the branches.
    private var repositoryPicker: some View {
        Menu {
            ForEach(git.roots, id: \.self) { root in
                Button {
                    git.root = root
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
            Button("New Branch from “\(tag)”…") { naming = Naming(kind: .newBranch(from: tag)) }
            Divider()
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(tag, forType: .string)
            }
        case .stashes:
            Button("Stash Changes…") { showsStash = true }
        case .all, .current:
            Button("Refresh") { Task { await git.refresh() } }
        }
    }

    @ViewBuilder private func branchMenu(_ branch: GitBranch) -> some View {
        let current = git.state.branch ?? "HEAD"
        if !branch.isCurrent {
            Button("Checkout") { git.perform(String(localized: "Checking out \(branch.name)…")) { try await $0.checkout(branch) } }
        }
        Button("New Branch from “\(branch.name)”…") { naming = Naming(kind: .newBranch(from: branch.name)) }
        if !branch.isCurrent {
            Divider()
            Button("Rebase “\(current)” onto “\(branch.name)”") { git.perform(String(localized: "Rebasing…")) { try await $0.rebase(onto: branch.name) } }
            Button("Merge “\(branch.name)” into “\(current)”") { git.perform(String(localized: "Merging…")) { try await $0.merge(branch.name) } }
            Button("Interactively Rebase “\(current)” onto “\(branch.name)”…") { interactiveBase = branch.name }
        }
        if branch.isCurrent {
            Divider()
            Button("Push…") { git.showsPush = true }
        }
        Divider()
        if !branch.isRemote {
            Button("Rename…") { naming = Naming(kind: .rename(branch.name)) }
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

/// A string as a sheet's item.
private struct Identified: Identifiable {
    let value: String
    var id: String { value }
}

extension GitOperation {
    var title: String {
        switch self {
        case .merge: String(localized: "merge")
        case .rebase: String(localized: "rebase")
        case .cherryPick: String(localized: "cherry-pick")
        case .revert: String(localized: "revert")
        }
    }
}

// MARK: The operation waiting

/// A merge or rebase that stopped: what it is doing, its conflicted files with each side to take, and the way on.
private struct OperationBanner: View {
    let git: ProjectGit
    let operation: GitOperation
    let open: (String) -> Void
    let askAgents: (() -> Void)?
    @State private var confirmsAbort = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: git.state.conflicts.isEmpty ? "pause.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(git.state.conflicts.isEmpty ? StudioColor.accent : StudioColor.failure)
                Text(verbatim: summary).font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                if !git.state.conflicts.isEmpty, let askAgents {
                    Button("Resolve with Agents", action: askAgents)
                        .help("Start a task for the agents to settle the conflicts")
                }
                Button("Continue") { git.perform(String(localized: "Continuing…")) { try await $0.continueOperation(operation) } }
                    .disabled(!git.state.conflicts.isEmpty)
                    .keyboardShortcut(.defaultAction)
                if operation.canSkip {
                    Button("Skip Commit") { git.perform(String(localized: "Skipping…")) { try await $0.skip(operation) } }
                }
                Button("Abort…", role: .destructive) { confirmsAbort = true }
            }
            ForEach(git.state.conflicts, id: \.self) { path in
                HStack(spacing: 8) {
                    FileIcon(fileName: (path as NSString).lastPathComponent)
                    Text(verbatim: path).font(.callout).lineLimit(1)
                    Spacer()
                    Button("Accept Yours") { accept(.yours, path) }
                    Button("Accept Theirs") { accept(.theirs, path) }
                    Button("Merge…") { open(path) }.buttonStyle(.borderedProminent)
                }
                .padding(.leading, 22)
            }
        }
        .controlSize(.small)
        .padding(10)
        .background(StudioColor.accent.opacity(0.06))
        .confirmationDialog("Abort the \(operation.title)?", isPresented: $confirmsAbort) {
            Button("Abort", role: .destructive) { git.perform(String(localized: "Aborting…")) { try await $0.abort(operation) } }
        } message: {
            Text("The branch goes back to how it was before; conflicts settled so far are thrown away.")
        }
    }

    private var summary: String {
        let branch = git.state.branch ?? "HEAD"
        var text = switch operation {
        case .rebase: String(localized: "Rebasing \(branch) onto \(git.state.incoming ?? "…")")
        case .merge: String(localized: "Merging \(git.state.incoming ?? "…") into \(branch)")
        case .cherryPick: String(localized: "Cherry-picking onto \(branch)")
        case .revert: String(localized: "Reverting on \(branch)")
        }
        if let step = git.state.step { text += " · " + String(localized: "commit \(step.done) of \(step.total)") }
        if let subject = git.state.stoppedSubject { text += ": " + subject }
        if !git.state.conflicts.isEmpty { text += " — " + String(localized: "\(git.state.conflicts.count) files in conflict") }
        return text
    }

    private func accept(_ side: ConflictSide, _ path: String) {
        git.perform(String(localized: "Settling \(path)…")) { try await $0.accept(side, for: [path], during: operation) }
    }
}

/// One conflicted file: each block with Yours, the common base and Theirs side by side and a choice of what goes
/// in, then saved and marked resolved. A file without readable blocks (binary, deleted on one side) is settled
/// whole.
private struct ConflictSheet: View {
    let git: ProjectGit
    let path: String
    let done: () -> Void
    @State private var versions: ConflictVersions?
    @State private var text: ConflictText?
    @State private var choices: [Int: ConflictText.Choice] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: path).font(.headline)
                Spacer()
                if let text { Text("\(choices.count) of \(text.blocks.count) settled").foregroundStyle(.secondary) }
            }
            .padding(14)
            Divider()
            if versions == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let text {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(text.blocks.enumerated()), id: \.offset) { index, block in
                            blockView(index, block)
                        }
                    }
                    .padding(14)
                }
            } else {
                note("This file has no conflict blocks to show (binary, or deleted on one side). Take one side whole.")
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Button("Accept Yours for the File") { settleWhole(.yours) }
                Button("Accept Theirs for the File") { settleWhole(.theirs) }
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button("Save and Mark Resolved") {
                    guard let text else { return }
                    let merged = text.resolved(choices)
                    git.perform(String(localized: "Saving \(path)…")) { [path] in try await $0.resolve(path, with: merged) }
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text == nil || choices.count < (text?.blocks.count ?? 0))
            }
            .padding(14)
        }
        .frame(minWidth: 900, minHeight: 560)
        .task {
            let operation = git.state.operation
            guard let repository = git.repository else { return }
            let loaded = await repository.versions(of: path, during: operation)
            versions = loaded
            text = loaded.working.flatMap { ConflictText($0, rebase: operation == .rebase) }
        }
    }

    private func blockView(_ index: Int, _ block: ConflictText.Block) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Conflict \(index + 1)").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("Take", selection: Binding(get: { choices[index] }, set: { choices[index] = $0 })) {
                    Text("Yours").tag(ConflictText.Choice?.some(.yours))
                    Text("Theirs").tag(ConflictText.Choice?.some(.theirs))
                    Text("Yours, then Theirs").tag(ConflictText.Choice?.some(.yoursThenTheirs))
                    Text("Theirs, then Yours").tag(ConflictText.Choice?.some(.theirsThenYours))
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            HStack(alignment: .top, spacing: 8) {
                side("Yours", block.yours, chosen: choices[index] == .yours)
                if let base = block.base { side("Base", base, chosen: false) }
                side("Theirs", block.theirs, chosen: choices[index] == .theirs)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioColor.hairline))
    }

    private func side(_ title: LocalizedStringKey, _ text: String, chosen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: text.isEmpty ? " " : text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(chosen ? StudioColor.accent.opacity(0.12) : StudioColor.hairline.opacity(0.25)))
        }
        .frame(maxWidth: .infinity)
    }

    private func settleWhole(_ side: ConflictSide) {
        let operation = git.state.operation
        git.perform(String(localized: "Settling \(path)…")) { [path] in try await $0.accept(side, for: [path], during: operation) }
        done()
    }
}

// MARK: Clean up

/// The branches that can go, all chosen to start with: merged ones, and ones whose remote branch was deleted
/// (usually merged there, maybe squashed). The remote's merged branches can go too, chosen one by one.
private struct CleanUpSheet: View {
    let git: ProjectGit
    let done: () -> Void
    @State private var chosen = Set<String>()
    @State private var chosenRemote = Set<String>()

    private var remoteMerged: [GitBranch] {
        let base = git.defaultBranch
        return git.branches.filter { $0.isRemote && $0.isMerged && $0.name != base && !["main", "master", "develop"].contains($0.remoteParts?.branch ?? "") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clean Up Branches").font(.headline)
            Text("Branches merged into \(git.defaultBranch ?? "the default branch") or whose remote branch was deleted. Branches with commits the default branch hasn’t are marked — squash-merged ones look like that too.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List {
                Section("Local") {
                    ForEach(git.removable) { branch in
                        Toggle(isOn: binding(branch.name, in: $chosen)) {
                            HStack {
                                Text(verbatim: branch.name)
                                if !branch.isMerged {
                                    Text("not merged").font(.caption).foregroundStyle(StudioColor.failure)
                                }
                                Spacer()
                                Text(branch.date, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !remoteMerged.isEmpty {
                    Section("On the remote (merged)") {
                        ForEach(remoteMerged) { branch in
                            Toggle(isOn: binding(branch.name, in: $chosenRemote)) {
                                HStack {
                                    Text(verbatim: branch.name)
                                    Spacer()
                                    Text(branch.date, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .frame(minHeight: 280)
            HStack {
                Button("Choose All") { chosen = Set(git.removable.map(\.name)) }
                Button("Choose None") { chosen = []; chosenRemote = [] }
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button(deleteTitle, role: .destructive) {
                    let local = Array(chosen), remote = Array(chosenRemote)
                    git.perform(String(localized: "Deleting branches…")) { repository in
                        var failed = await repository.deleteBranches(local, force: true)
                        failed += await repository.deleteRemoteBranches(remote)
                        if !failed.isEmpty { throw HostFailure(failed.map { "\($0.name): \($0.error)" }.joined(separator: "\n")) }
                    }
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty && chosenRemote.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 560, height: 520)
        .onAppear { chosen = Set(git.removable.map(\.name)) }
    }

    private var deleteTitle: String {
        chosenRemote.isEmpty
            ? String(localized: "Delete \(chosen.count) Branches")
            : String(localized: "Delete \(chosen.count) Here and \(chosenRemote.count) on the Remote")
    }

    private func binding(_ name: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(name) }, set: { if $0 { set.wrappedValue.insert(name) } else { set.wrappedValue.remove(name) } })
    }
}

// MARK: Interactive rebase

/// The branch's commits since a base, oldest first: dragged into a new order, each picked, reworded, squashed,
/// fixed up or dropped, then rebased in one go.
private struct InteractiveRebaseSheet: View {
    let git: ProjectGit
    @State var base: String
    let done: () -> Void
    @State private var steps: [RebaseStep] = []
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Interactive Rebase").font(.headline)
            HStack {
                Text("Commits of \(git.state.branch ?? "HEAD") since")
                TextField("main", text: $base)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                    .onSubmit { Task { await load() } }
                Button("Show") { Task { await load() } }
                if loading { ProgressView().controlSize(.small) }
            }
            if let error {
                Text(verbatim: error).font(.callout).foregroundStyle(StudioColor.failure)
            }
            List {
                ForEach($steps) { $step in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 10) {
                            Picker("Action", selection: $step.action) {
                                ForEach(RebaseAction.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 90)
                            Text(verbatim: String(step.commit.hash.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Text(verbatim: step.commit.subject)
                                .strikethrough(step.action == .drop)
                                .foregroundStyle(step.action == .drop ? .secondary : .primary)
                                .lineLimit(1)
                            Spacer()
                            Text(verbatim: step.commit.author).font(.caption).foregroundStyle(.secondary)
                        }
                        if step.action == .reword {
                            TextField("New message", text: Binding(get: { step.message ?? step.commit.subject }, set: { step.message = $0 }), axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                                .padding(.leading, 100)
                        }
                    }
                }
                .onMove { steps.move(fromOffsets: $0, toOffset: $1) }
            }
            .frame(minHeight: 300)
            Text("Drag commits to reorder them; the oldest is at the top. Squash and fixup join a commit to the one above it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button("Start Rebasing") {
                    let plan = steps, onto = base
                    git.perform(String(localized: "Rebasing…")) { try await $0.rebaseInteractively(onto: onto, plan: plan) }
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(steps.isEmpty || steps.first.map { $0.action == .squash || $0.action == .fixup } == true)
            }
        }
        .padding(18)
        .frame(width: 720, height: 560)
        .task { await load() }
    }

    private func load() async {
        guard let repository = git.repository, !base.isEmpty else { return }
        loading = true
        defer { loading = false }
        do {
            steps = try await repository.commits(since: base).map { RebaseStep(commit: $0) }
            error = steps.isEmpty ? String(localized: "The branch has no commits since \(base).") : nil
        } catch {
            steps = []
            self.error = error.localizedDescription
        }
    }
}

/// A name for a new branch, or a branch's new name.
private struct NameSheet: View {
    let naming: GitPanel.Naming
    let finish: (String?) -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch naming.kind {
            case .newBranch(let from): Text("New Branch from \(from ?? "HEAD")").font(.headline)
            case .rename(let old): Text("Rename \(old)").font(.headline)
            case .fromStash(let stash): Text("New Branch from \(stash.ref)").font(.headline)
            }
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).onSubmit(submit)
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("OK", action: submit).keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 380)
        .onAppear { if case .rename(let old) = naming.kind { name = old } }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    private func submit() {
        guard !trimmed.isEmpty else { return }
        finish(trimmed)
    }
}
