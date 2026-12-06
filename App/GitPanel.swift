import Environments
import StudioArt
import SwiftUI

/// The bottom panel's Git tab, after JetBrains' Git tool window: the repository's branches with what each is
/// ahead and behind and whether it can go, the operation that stopped and its conflicts above them.
struct GitPanel: View {
    let git: ProjectGit
    /// Starts a task for the agents with a title and what it is about.
    let askAgents: (String, String) -> Void
    @State private var selection = Set<GitBranch.ID>()
    @State private var filter = Filter.local
    @State private var search = ""
    @State private var showsCleanUp = false
    @State private var interactiveBase: String?
    @State private var conflictPath: String?
    @State private var naming: Naming?
    @State private var showsStash = false
    @AppStorage("GitPanelMode") private var mode = Mode.log

    enum Mode: String { case log, branches, stashes }
    enum Filter: Hashable { case local, remote, removable }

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

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = git.error {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
                    Text(verbatim: error).font(.callout).textSelection(.enabled).lineLimit(4)
                    Spacer()
                    Button { git.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                }
                .padding(8)
                .background(StudioColor.failure.opacity(0.08))
            }
            if let operation = git.state.operation {
                OperationBanner(git: git, operation: operation, open: { conflictPath = $0 }) {
                    let files = git.state.conflicts.map { "- `\($0)`" }.joined(separator: "\n")
                    askAgents(String(localized: "Resolve the \(operation.title) conflicts"),
                              String(localized: "Git stopped a \(operation.title) on conflicts in \(git.root ?? ""). Settle them keeping what each side meant, mark each file resolved with git add, and don't continue or abort the \(operation.title) — I do that.\n\n\(files)"))
                }
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            switch mode {
            case .log:
                GitLogView(git: git, search: search,
                           newBranch: { naming = Naming(kind: .newBranch(from: $0)) },
                           rebaseInteractively: { interactiveBase = $0 })
            case .branches:
                branchTable
            case .stashes:
                GitStashView(git: git, search: search, branch: { naming = Naming(kind: .fromStash($0)) }, stashChanges: { showsStash = true })
            }
        }
        .task { await git.refresh() }
        #if DEBUG
        // `-StudioGitPush YES` opens Push, for screenshots.
        .onChange(of: git.log.isEmpty) {
            guard !git.log.isEmpty else { return }
            if UserDefaults.standard.bool(forKey: "StudioGitPush") { git.showsPush = true }
            if UserDefaults.standard.bool(forKey: "StudioGitCommitWindow") { git.showsCommit = true }
        }
        #endif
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

    // MARK: Bar

    private var bar: some View {
        HStack(spacing: 10) {
            if git.roots.count > 1 {
                Picker("Repository", selection: Binding(get: { git.root ?? "" }, set: { git.root = $0 })) {
                    ForEach(git.roots, id: \.self) { Text(verbatim: ($0 as NSString).lastPathComponent).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(StudioColor.accent)
                Text(verbatim: git.state.branch ?? (git.branches.isEmpty ? "" : String(localized: "detached HEAD"))).fontWeight(.semibold)
                if let current = currentBranch {
                    if current.ahead > 0 { Text(verbatim: "↑\(current.ahead)").foregroundStyle(StudioColor.success) }
                    if current.behind > 0 { Text(verbatim: "↓\(current.behind)").foregroundStyle(StudioColor.accent) }
                }
            }
            .font(.callout.monospacedDigit())
            .padding(.trailing, 4)
            Picker("View", selection: $mode) {
                Text("Log").tag(Mode.log)
                Text("Branches").tag(Mode.branches)
                Text(git.stashes.isEmpty ? "Stashes" : "Stashes (\(git.stashes.count))").tag(Mode.stashes)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            switch mode {
            case .log:
                Picker("Show", selection: Binding(get: { git.logScope }, set: { git.logScope = $0 })) {
                    Text("All Branches").tag(GitLogScope.all)
                    Text("Current Branch").tag(GitLogScope.current)
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            case .stashes:
                EmptyView()
            case .branches:
                Picker("Show", selection: $filter) {
                    Text("Local").tag(Filter.local)
                    Text("Remote").tag(Filter.remote)
                    Text("Can Go (\(git.removable.count))").tag(Filter.removable)
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                TextField(mode == .log ? "Message, author, hash" : mode == .stashes ? "Stash message" : "Branch or commit", text: $search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .accessibilityLabel("Clear")
                }
            }
            .font(.callout)
            .padding(.horizontal, 7)
            .frame(width: 200, height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            Spacer()
            if let busy = git.busy {
                ProgressView().controlSize(.small)
                Text(verbatim: busy).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Button { git.showsCommit = true } label: { Label("Commit…", systemImage: "checkmark.seal") }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut("k", modifiers: [.command, .option])
                .help("Commit: choose the files and hunks and write the message (⌥⌘K)")
                .disabled(git.state.operation != nil && git.state.operation != .merge)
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
            .help("More: Interactive Rebase, Clean Up, Refresh")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 36)
        .disabled(git.busy != nil)
    }

    private var currentBranch: GitBranch? { git.branches.first(where: \.isCurrent) }

    // MARK: Branches

    private var shown: [GitBranch] {
        let branches = switch filter {
        case .local: git.branches.filter { !$0.isRemote }
        case .remote: git.branches.filter(\.isRemote)
        case .removable: git.removable
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? branches : branches.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.subject.localizedCaseInsensitiveContains(query) }
    }

    private var branchTable: some View {
        Table(shown, selection: $selection) {
            TableColumn("Branch") { branch in
                HStack(spacing: 6) {
                    Image(systemName: branch.isCurrent ? "checkmark.circle.fill" : branch.isRemote ? "cloud" : "arrow.triangle.branch")
                        .foregroundStyle(branch.isCurrent ? StudioColor.accent : .secondary)
                        .frame(width: 14)
                    Text(verbatim: branch.name).fontWeight(branch.isCurrent ? .semibold : .regular)
                }
            }
            .width(min: 140, ideal: 240)
            TableColumn("State") { branch in
                HStack(spacing: 6) {
                    if branch.ahead > 0 { Text(verbatim: "↑\(branch.ahead)").foregroundStyle(StudioColor.success) }
                    if branch.behind > 0 { Text(verbatim: "↓\(branch.behind)").foregroundStyle(StudioColor.accent) }
                    if branch.upstreamGone { badge("remote gone", StudioColor.failure) }
                    if branch.isMerged && !branch.isCurrent { badge("merged", .secondary) }
                }
                .font(.caption.monospacedDigit())
            }
            .width(min: 80, ideal: 150)
            TableColumn("Last Commit") { branch in
                Text(verbatim: branch.subject).foregroundStyle(.secondary).lineLimit(1)
            }
            TableColumn("Date") { branch in
                Text(branch.date, format: .relative(presentation: .named)).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 110)
        }
        .contextMenu(forSelectionType: GitBranch.ID.self) { ids in
            menu(for: git.branches.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if ids.count == 1, let branch = git.branches.first(where: { ids.contains($0.id) }), !branch.isCurrent {
                git.perform(String(localized: "Checking out \(branch.name)…")) { try await $0.checkout(branch) }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private func menu(for branches: [GitBranch]) -> some View {
        if branches.count == 1, let branch = branches.first {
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
            Divider()
            if !branch.isRemote {
                Button("Rename…") { naming = Naming(kind: .rename(branch.name)) }
            }
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch.name, forType: .string)
            }
        }
        let local = branches.filter { !$0.isRemote && !$0.isCurrent }.map(\.name)
        let remote = branches.filter(\.isRemote).map(\.name)
        if !local.isEmpty || !remote.isEmpty { Divider() }
        if !local.isEmpty {
            Button(local.count == 1 ? "Delete" : "Delete \(local.count) Branches", role: .destructive) {
                git.perform(String(localized: "Deleting…")) { repository in
                    let failed = await repository.deleteBranches(local, force: true)
                    if !failed.isEmpty { throw HostFailure(failed.map { "\($0.name): \($0.error)" }.joined(separator: "\n")) }
                }
            }
        }
        if !remote.isEmpty {
            Button(remote.count == 1 ? "Delete on the Remote" : "Delete \(remote.count) Branches on the Remote", role: .destructive) {
                git.perform(String(localized: "Deleting on the remote…")) { repository in
                    let failed = await repository.deleteRemoteBranches(remote)
                    if !failed.isEmpty { throw HostFailure(failed.map { "\($0.name): \($0.error)" }.joined(separator: "\n")) }
                }
            }
        }
    }

    private func badge(_ text: LocalizedStringKey, _ color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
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
    let askAgents: () -> Void
    @State private var confirmsAbort = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: git.state.conflicts.isEmpty ? "pause.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(git.state.conflicts.isEmpty ? StudioColor.accent : StudioColor.failure)
                Text(verbatim: summary).font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                if !git.state.conflicts.isEmpty {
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
