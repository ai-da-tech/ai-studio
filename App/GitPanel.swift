import CodeEditing
import Environments
import StudioArt
import SwiftUI
import SourceControl

/// Git, one page among the code's tabs (the user, 2026-12-14: the diff and Git are the same thing): Changes — the
/// changed files with their boxes and the commit, and the picked file's diff beside them across the page — and
/// History — the branches on the left, the log of what is chosen there with its graph, the chosen commit and its
/// diff, after JetBrains' Git tool window. The repository shown, Fetch, Update, Push and Commit are in the bar above
/// both.
struct GitPanel: View {
    let git: ProjectGit
    /// The working copy's changes, read again after what Git does here.
    let changes: ProjectChanges
    let draft: GitDraft
    let externalChanges: Bool
    /// Starts a task for the agents with a title and what it is about; nil in AI Studio Code, which has no agents.
    let askAgents: ((String, String) -> Void)?
    let openFile: (URL) -> Void
    let diff: (ProjectChanges.Shown) -> AnyView
    @State private var search = ""
    @State private var showsCleanUp = false
    @State private var showsBranchAcross = false
    #if DEBUG
    @State private var openedDebugSheets = false
    #endif


    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            banners
            if git.part == .changes {
                changesSide
            } else {
                RememberedSplit(storageKey: "GitHistoryBranches", minLeading: 200, minTrailing: 520, defaultFraction: 0.22, panel: .leading) {
                    GitBranchesView(git: git, changes: changeCounts, open: {})
                } trailing: {
                    log
                }
            }
        }
        .task {
            changes.refresh()
            await git.refresh()
            await git.refreshSummaries()
        }
        .task(id: git.localRoot) { await git.observeLocalHead() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            changes.refresh()
            Task {
                await git.refresh()
                await git.refreshSummaries()
            }
        }
        #if DEBUG
        // `-StudioGitPush YES` and `-StudioGitCommitWindow YES` open Push and Commit, for screenshots.
        // Also when the page opens on a log already read.
        .onChange(of: git.log.isEmpty, initial: true) {
            guard !git.log.isEmpty, !openedDebugSheets else { return }
            openedDebugSheets = true
            if UserDefaults.standard.bool(forKey: "StudioGitPush") { git.showsPush = true }
            if UserDefaults.standard.bool(forKey: "StudioGitCommitWindow") { git.showsCommit = true }
            // `-StudioBranchAcross <name>` opens Branch in Repositories with the name.
            if UserDefaults.standard.string(forKey: "StudioBranchAcross") != nil { showsBranchAcross = true }
            // `-StudioSheet stash|cleanUp|rebase|conflict|naming` opens that sheet; conflict on a file in no conflict.
            if DebugSheet.wants("stash") { git.showsStashSheet = true }
            if DebugSheet.wants("cleanUp") { showsCleanUp = true }
            if DebugSheet.wants("rebase") { git.interactiveBase = "HEAD~5" }
            if DebugSheet.wants("conflict") { git.settling = git.state.conflicts.last ?? "README.md" }
            if DebugSheet.wants("naming") { git.naming = GitNaming(kind: .rename(currentBranch?.name ?? "main")) }
        }
        #endif
        .sheet(isPresented: $showsBranchAcross) { BranchAcrossSheet(git: git) { showsBranchAcross = false } }
        .sheet(isPresented: Binding(get: { git.showsStashSheet }, set: { git.showsStashSheet = $0 })) { StashChangesSheet(git: git) { git.showsStashSheet = false } }
        .sheet(isPresented: $showsCleanUp) { CleanUpSheet(git: git) { showsCleanUp = false } }
        .sheet(item: Binding(get: { git.interactiveBase.map(Identified.init) }, set: { git.interactiveBase = $0?.value })) { base in
            InteractiveRebaseSheet(git: git, base: base.value) { git.interactiveBase = nil }
        }
        .sheet(item: Binding(get: { git.settling.map(Identified.init) }, set: { git.settling = $0?.value })) { path in
            ConflictSheet(git: git, path: path.value) { git.settling = nil }
        }
        .sheet(item: Binding(get: { git.naming }, set: { git.naming = $0 })) { naming in
            NameSheet(naming: naming) { name in
                git.naming = nil
                guard let name else { return }
                switch naming.kind {
                case .newBranch(let from): git.perform(String(localized: "Creating \(name)…")) { try await $0.newBranch(name, from: from) }
                case .rename(let old): git.perform(String(localized: "Renaming \(old)…")) { try await $0.rename(old, to: name) }
                case .fromStash(let stash): git.perform(String(localized: "Creating \(name)…")) { try await $0.branch(name, from: stash) }
                }
            }
        }
    }

    /// What is changed now: the files with the commit on the left, the picked one's diff across the rest.
    private var changesSide: some View {
        RememberedSplit(storageKey: "GitChangesList", minLeading: 240, minTrailing: 380, panel: .resizableLeading, hidesLeading: externalChanges) {
            if !externalChanges {
                changeList
            }
        } trailing: {
            Group {
                if let shown = changes.shown {
                    diff(shown)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: changedHere == 0 ? "checkmark.circle" : "plusminus")
                            .font(.title)
                            .foregroundStyle(.tertiary)
                        Text(changedHere == 0 ? (scope.map { "Nothing is changed in \(($0 as NSString).lastPathComponent)" } ?? "Nothing is changed") : "Pick a file to see its diff")
                            .font(.callout.weight(.medium))
                        if changedHere == 0 {
                            Button("Show the History") { git.part = .history }
                                .buttonStyle(.link)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The diff is there at once: the first changed file's, until another is picked.
        .onAppear {
            changes.scope = scope
            changes.showFirst()
        }
        .onChange(of: scope) { changes.scope = scope }
        .onChange(of: changes.count) { changes.showFirst() }
    }

    var changeList: some View {
        VStack(spacing: 0) {
            ChangesPanel(changes: changes, openFile: openFile, commit: { git.showCommit(in: $0) },
                         summaries: git.summaries, git: git, root: scope, draft: draft)
                .padding(.top, 8)
            otherRepositories
        }
    }

    /// How many files are changed in the repository shown, or in all.
    private var changedHere: Int {
        changes.repositories.filter { scope == nil || $0.root == scope }.reduce(0) { $0 + $1.files.count }
    }

    /// The repository whose changes are shown: Git's, when the project has more than one.
    private var scope: String? {
        git.roots.count > 1 ? git.root : nil
    }

    /// The project's other repositories with changes, each a click away: the list keeps to Git's repository.
    @ViewBuilder private var otherRepositories: some View {
        let others = changes.repositories.filter { $0.root != scope && !$0.files.isEmpty }
        if scope != nil, !others.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Rectangle().fill(StudioColor.hairline).frame(height: 1).padding(.horizontal, -12)
                Text("Changed in other repositories").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                ForEach(others) { repository in
                    Button { git.selectRepository(repository.root) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "shippingbox").foregroundStyle(StudioColor.accent)
                            Text(verbatim: repository.name)
                            Spacer()
                            Text(verbatim: "\(repository.files.count)").font(.caption.monospacedDigit()).foregroundStyle(StudioColor.waiting)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show \(repository.name)’s changes")
                }
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
    }

    @ViewBuilder private var banners: some View {
        if let error = git.error {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
                Text(verbatim: error).font(.callout).textSelection(.enabled).lineLimit(4)
                Spacer()
                Button { git.error = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close").accessibilityLabel("Close")
            }
            .padding(8)
            .background(StudioColor.failure.opacity(0.08))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
        }
        // A merge or rebase that stopped — or files left in conflict by none, as a stash applied over changes or a
        // pull that ended leave them: then Update failed with git's "unmerged files" and nothing said what to do.
        if git.state.operation != nil || !git.state.conflicts.isEmpty {
            let operation = git.state.operation
            OperationBanner(git: git, operation: operation, open: { git.settling = $0 }, askAgents: askAgents.map { askAgents in {
                let files = git.state.conflicts.map { "- `\($0)`" }.joined(separator: "\n")
                let title = operation?.title ?? String(localized: "merge")
                askAgents(String(localized: "Resolve the \(title) conflicts"),
                          String(localized: "Git stopped a \(title) on conflicts in \(git.root ?? ""). Settle them keeping what each side meant, mark each file resolved with git add, and don't continue or abort the \(title) — I do that.\n\n\(files)"))
            } })
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
        }
    }

    /// How many files each repository has changed, by its root.
    private var changeCounts: [String: Int] {
        Dictionary(changes.repositories.map { ($0.root, $0.files.count) }, uniquingKeysWith: +)
    }

    @ViewBuilder private var log: some View {
        if git.showsStashes {
            GitStashView(git: git, search: search, branch: { git.naming = GitNaming(kind: .fromStash($0)) }, stashChanges: { git.showsStashSheet = true })
        } else {
            GitLogView(git: git, search: search,
                       newBranch: { git.naming = GitNaming(kind: .newBranch(from: $0)) },
                       rebaseInteractively: { git.interactiveBase = $0 })
        }
    }


    // MARK: Bar

    /// Whose Git this is, then the search through the log, and the actions. The repository leads the bar in the
    /// accent (the user, 2026-12-14: opening Git it wasn't clear whose it was); with several it is a menu of them.
    private var bar: some View {
        GeometryReader { proxy in
            let narrow = proxy.size.width < 630
            HStack(spacing: narrow ? 6 : 10) {
                repositoryTitle
                if narrow {
                    partPicker.pickerStyle(.menu).controlSize(.small).frame(maxWidth: 130)
                } else {
                    partPicker.pickerStyle(.segmented).fixedSize()
                }
                if git.part == .history {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                        TextField(git.showsStashes ? "Stash message" : "Message, author, hash", text: $search)
                            .textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                                .buttonStyle(.borderless)
                                .help("Clear").accessibilityLabel("Clear")
                        }
                    }
                    .font(.callout)
                    .padding(.horizontal, 7)
                    .frame(minWidth: 65, idealWidth: 220, maxWidth: 220, minHeight: 24, maxHeight: 24)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                }
                Spacer(minLength: 0)
                actions(width: proxy.size.width)
            }
            .padding(.horizontal, narrow ? 8 : 12)
            .frame(height: 40)
        }
        .frame(height: 40)
        .studioGlassBar()
    }

    private var partPicker: some View {
        Picker("Git", selection: Binding(get: { git.part }, set: { git.part = $0 })) {
            Text(changedHere > 0 ? "Changes · \(changedHere)" : "Changes").tag(ProjectGit.Part.changes)
            Text("History").tag(ProjectGit.Part.history)
        }.labelsHidden()
    }

    private var repositoryTitle: some View {
        let name = git.root.map { ($0 as NSString).lastPathComponent } ?? ""
        let label = HStack(spacing: 5) {
            Image(systemName: "shippingbox.fill").foregroundStyle(StudioColor.accent)
            Text(verbatim: name).fontWeight(.semibold).lineLimit(1)
            if let branch = git.state.branch {
                Image(systemName: "arrow.triangle.branch").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: branch).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if git.roots.count > 1 {
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6).fill(StudioColor.accent.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(StudioColor.accent.opacity(0.35)))
        .frame(maxWidth: 260, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .help(Text(verbatim: git.root ?? ""))
        return Group {
            if git.roots.count > 1 {
                Menu {
                    ForEach(git.roots, id: \.self) { root in
                        Toggle(isOn: Binding(get: { git.root == root }, set: { if $0 { git.selectRepository(root) } })) {
                            Text(verbatim: (root as NSString).lastPathComponent)
                            if let branch = git.summaries[root]?.branch { Text(verbatim: branch) }
                        }
                    }
                } label: { label }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help("The repository Git shows: \(git.roots.count) in the project")
            } else {
                label
            }
        }
    }

    @ViewBuilder private var remoteActions: some View {
        Button { git.perform(String(localized: "Fetching…")) { try await $0.fetch() } } label: {
            Label("Fetch", systemImage: "arrow.down.circle")
        }
        .help("Fetch every remote and forget the branches they deleted")
        Button { git.perform(String(localized: "Updating…")) { try await $0.update() } } label: {
            Label("Update", systemImage: "arrow.triangle.2.circlepath")
        }
        .help(git.state.conflicts.isEmpty ? "Update Project: rebase the branch on its upstream, local changes put aside and back" : "Settle the files in conflict first: Git can't update over them")
        .disabled(!git.state.conflicts.isEmpty || git.state.operation != nil)
        if let base = rebaseBase {
            Button { git.perform(String(localized: "Rebasing on \(base)…")) { try await $0.rebaseOnDefault() } } label: {
                Label("Rebase on \(base)", systemImage: "arrow.triangle.pull")
            }
            .help(git.state.conflicts.isEmpty ? "Fetch, then rebase this branch on the remote’s \(base), local changes put aside and back" : "Settle the files in conflict first: Git can't rebase over them")
            .disabled(!git.state.conflicts.isEmpty || git.state.operation != nil)
        }
        Button { git.showsPush = true } label: {
            Label(currentBranch.map { $0.ahead > 0 ? String(localized: "Push \($0.ahead)") : String(localized: "Push") } ?? String(localized: "Push"),
                  systemImage: "arrow.up.circle")
        }
        .help("Push: see the commits that go and send them")
        .disabled(git.state.operation != nil)
    }

    /// What is going on, then Fetch, Update, Push, the rest in a menu, and Commit.
    private func actions(width: CGFloat) -> some View {
        HStack(spacing: 8) {
            if let busy = git.busy {
                ProgressView().controlSize(.small)
                if width >= 980 { Text(verbatim: busy).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            if width >= 630 {
                HStack(spacing: 2) {
                    if width >= (git.part == .history ? 1040 : 870) {
                        remoteActions.labelStyle(.titleAndIcon)
                    } else {
                        remoteActions.labelStyle(.iconOnly)
                    }
                }
                .buttonStyle(.accessoryBar)
            }
            Menu {
                if width < 630 {
                    remoteActions
                    Divider()
                }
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
                Button("Stash Changes…", systemImage: "tray.and.arrow.down") { git.showsStashSheet = true }
                Button("Interactive Rebase…", systemImage: "list.number") { git.interactiveBase = git.defaultBranch ?? "" }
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
            Button { git.showsCommit = true } label: {
                if width < 630 {
                    Image(systemName: "checkmark.seal").accessibilityLabel("Commit…")
                } else {
                    Label("Commit…", systemImage: "checkmark.seal").labelStyle(.titleAndIcon)
                }
            }
                .buttonStyle(.glassProminent)
                .keyboardShortcut("k", modifiers: [.command, .option])
                .help("Commit: choose the files and hunks and write the message (⌥⌘K)")
                .disabled(git.state.operation != nil && git.state.operation != .merge)
        }
        .buttonStyle(.borderless)
        // The size of the branch beside them and of the search: one line of one size across the bar.
        .font(.callout)
        .controlSize(.small)
        .fixedSize()
        .disabled(git.busy != nil)
    }

    private var currentBranch: GitBranch? { git.branches.first(where: \.isCurrent) }

    /// The default branch's name, when a branch other than it is checked out: what Rebase puts the branch on.
    private var rebaseBase: String? {
        guard let base = git.defaultBranch.map({ $0.hasPrefix("origin/") ? String($0.dropFirst("origin/".count)) : $0 }),
              let branch = git.state.branch, branch != base else { return nil }
        return base
    }

}

/// A name the Git tab asks for: a new branch's, a branch's new one, or a branch made of a stash.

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
    /// nil: files in conflict that no operation waits on.
    let operation: GitOperation?
    let open: (String) -> Void
    let askAgents: (() -> Void)?
    @State private var confirmsAbort = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FlowLayout(spacing: 6, centerVertically: true) {
                HStack(spacing: 5) {
                    Image(systemName: git.state.conflicts.isEmpty ? "pause.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(git.state.conflicts.isEmpty ? StudioColor.accent : StudioColor.failure)
                    Text(verbatim: summary).font(.callout.weight(.medium)).lineLimit(1).help(Text(verbatim: summary))
                }
                if !git.state.conflicts.isEmpty, let askAgents {
                    Button("Resolve with Agents", action: askAgents)
                        .help("Start a task for the agents to settle the conflicts")
                }
                if let operation {
                    Button("Continue") { git.perform(String(localized: "Continuing…")) { try await $0.continueOperation(operation) } }
                        .disabled(!git.state.conflicts.isEmpty)
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                    if operation.canSkip {
                        Button("Skip Commit") { git.perform(String(localized: "Skipping…")) { try await $0.skip(operation) } }
                    }
                    Button("Abort…", role: .destructive) { confirmsAbort = true }
                } else {
                    Button("Undo the Conflicts…", role: .destructive) { confirmsAbort = true }
                        .help("Put the files in conflict back as they are in the last commit")
                }
            }
            ForEach(git.state.conflicts, id: \.self) { path in
                FlowLayout(spacing: 6, centerVertically: true) {
                    HStack(spacing: 5) {
                        FileIcon(fileName: (path as NSString).lastPathComponent)
                        Text(verbatim: path).font(.callout).lineLimit(1).truncationMode(.middle).help(Text(verbatim: path))
                    }
                    Button("Mark Resolved") {
                        git.perform(String(localized: "Settling \(path)…")) { try await $0.markSettled([path]) }
                    }
                    .help("Settled by hand in the editor: mark it resolved")
                    Button("Accept Yours") { accept(.yours, path) }
                    Button("Accept Theirs") { accept(.theirs, path) }
                    Button("Merge…") { open(path) }.buttonStyle(.glassProminent)
                }
                .padding(.leading, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .controlSize(.small)
        .padding(10)
        .background(StudioColor.accent.opacity(0.06))
        .confirmationDialog(operation.map { String(localized: "Abort the \($0.title)?") } ?? String(localized: "Undo the conflicts?"), isPresented: $confirmsAbort) {
            if let operation {
                Button("Abort", role: .destructive) { git.perform(String(localized: "Aborting…")) { try await $0.abort(operation) } }
            } else {
                let files = git.state.conflicts
                Button("Undo", role: .destructive) { git.perform(String(localized: "Undoing…")) { try await $0.discardConflicts(files) } }
            }
        } message: {
            if operation != nil {
                Text("The branch goes back to how it was before; conflicts settled so far are thrown away.")
            } else {
                Text("The files in conflict go back to the last commit; what was merged into them is thrown away. A stash that was applied stays in the stash list.")
            }
        }
    }

    private var summary: String {
        let branch = git.state.branch ?? "HEAD"
        var text = switch operation {
        case nil: String(localized: "Files in conflict on \(branch): settle each, then commit")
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

/// One conflicted file: each block with Yours, the common base and Theirs side by side, a choice of what goes in
/// and the result, which can be edited by hand; then saved and marked resolved. A file without readable blocks (binary, deleted on one side) is settled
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
                Button("Cancel", action: done).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Save and Mark Resolved") {
                    guard let text else { return }
                    let merged = text.resolved(choices)
                    git.perform(String(localized: "Saving \(path)…")) { [path] in try await $0.resolve(path, with: merged) }
                    done()
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(text == nil || choices.count < (text?.blocks.count ?? 0))
            }
            .padding(14)
        }
        // Small enough for a small screen or windows side by side (@architect, 2026-12-15).
        .frame(minWidth: 640, minHeight: 440)
        .task {
            let operation = git.state.operation
            guard let repository = git.repository else { return }
            let loaded = await repository.versions(of: path, during: operation)
            versions = loaded
            // git leaves the markers without the base: it comes from the file merged again with diff3.
            let merged = await repository.mergedWithBase(path).flatMap { ConflictText($0, rebase: operation == .rebase) }
            text = loaded.working.flatMap { ConflictText($0, rebase: operation == .rebase) }?.withBases(from: merged)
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
                    Text("Edited").tag(ConflictText.Choice?.some(.custom(result(index, block))))
                }
                .adaptiveSegmentedPicker()
            }
            HStack(alignment: .top, spacing: 8) {
                side("Yours", block.yours, chosen: choices[index] == .yours)
                if let base = block.base { side("Base", base, chosen: false) }
                side("Theirs", block.theirs, chosen: choices[index] == .theirs)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(choices[index] == nil ? "Result — choose above, or write it here" : "Result").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: Binding(get: { result(index, block) }, set: { choices[index] = .custom($0) }))
                    .font(.code())
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(height: min(max(CGFloat(result(index, block).split(separator: "\n", omittingEmptySubsequences: false).count) * 17 + 14, 48), 240))
                    .background(RoundedRectangle(cornerRadius: 6).fill(StudioColor.success.opacity(choices[index] == nil ? 0.04 : 0.1)))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioColor.hairline))
    }

    /// What the block becomes as chosen so far; empty until something is.
    private func result(_ index: Int, _ block: ConflictText.Block) -> String {
        choices[index].map { ConflictText.text(of: block, $0) } ?? ""
    }

    private func side(_ title: LocalizedStringKey, _ text: String, chosen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: text.isEmpty ? " " : text)
                .font(.code())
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
                    if git.removable.isEmpty {
                        Text("Nothing to clean up: no local branch is merged or has lost its remote branch.")
                            .foregroundStyle(.secondary)
                    }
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
                Button("Cancel", action: done).buttonStyle(.glass).keyboardShortcut(.cancelAction)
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
                            Text(verbatim: String(step.commit.hash.prefix(8))).font(.code(-2)).foregroundStyle(.secondary)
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
                Button("Cancel", action: done).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Start Rebasing") {
                    let plan = steps, onto = base
                    git.perform(String(localized: "Rebasing…")) { try await $0.rebaseInteractively(onto: onto, plan: plan) }
                    done()
                }
                .buttonStyle(.glassProminent)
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
    let naming: GitNaming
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
                Button("Cancel") { finish(nil) }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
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
