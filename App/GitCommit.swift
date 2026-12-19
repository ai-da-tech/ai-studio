import Environments
import StudioArt
import SwiftUI
import SourceControl

/// JetBrains' Commit window: the changed files with a check each, the chosen file's hunks with a check each for
/// committing part of it, the message, Amend, and Commit or Commit and Push. What the user staged elsewhere
/// stays staged: the commit is built in an index of its own. In a project of several repositories every
/// repository with changes is listed, and one message makes a commit in each repository with files checked.
struct CommitSheet: View {
    let git: ProjectGit
    let done: () -> Void
    /// Opens Push once the commit is made.
    let push: () -> Void

    /// A file of a repository, as the window keeps its checks.
    private struct Key: Hashable {
        let root: String
        let path: String
    }

    /// The repositories listed, in the project's order: the one the window was opened on, and every other with changes.
    @State private var roots: [String] = []
    @State private var files: [String: [ChangedFile]] = [:]
    /// Files going in whole.
    @State private var included = Set<Key>()
    /// Files going in part: the hunks chosen.
    @State private var partial: [Key: Set<Int>] = [:]
    @State private var patches: [Key: FilePatch] = [:]
    @State private var shown: Key?
    @State private var message = ""
    @State private var amend = false
    @State private var loading = true
    @State private var working = false
    /// What went wrong reading the changes, and what went wrong committing, pushing or keeping a changelist: apart,
    /// as a read after a failed commit took the commit's reason away (@architect, 2026-12-15).
    @State private var loadError: String?
    @State private var actionError: String?
    /// The reads of the changes: only the newest one's answer is shown.
    @State private var reads = Freshness()
    /// Whether the changes have been read once: later reads keep what the user checked.
    @State private var loadedOnce = false
    /// The repository Amend changes, fixed when it is ticked: the repository checked, or the one the window was
    /// opened on — never the first one listed, which may be another (@architect, 2026-12-15).
    @State private var amendTarget: String?
    /// That repository's last commit, as Amend will change it: its subject.
    @State private var amendSubject: String?
    /// Why a file's hunks couldn't be read, by file: said in the pane with Retry, not "Loading…" for good.
    @State private var patchErrors: [Key: String] = [:]
    @State private var changelists: [String: GitChangelists] = [:]
    /// The changelist being named: a new one (nil inside) or one renamed, in a repository.
    @State private var naming: NamingList?
    @State private var listName = ""

    private struct NamingList: Identifiable {
        let root: String
        let old: String?
        /// Files to move into a new list.
        let moving: [String]
        var id: String { root + "\u{1F}" + (old ?? "new") }
    }

    private enum Check { case none, part, whole }

    private var isMulti: Bool { roots.count > 1 }

    private func check(_ key: Key) -> Check {
        if included.contains(key) { return .whole }
        return partial[key].map { $0.isEmpty ? .none : .part } ?? .none
    }

    private func keys(_ root: String) -> [Key] { (files[root] ?? []).map { Key(root: root, path: $0.path) } }
    private var allKeys: [Key] { roots.flatMap(keys) }
    private func file(_ key: Key) -> ChangedFile? { files[key.root]?.first { $0.path == key.path } }
    /// A file in conflict can't be checked, one by one or with its group: committed, its conflict markers would go
    /// in as settled (@architect, 2026-12-15).
    private func isConflicted(_ key: Key) -> Bool { file(key)?.kind == .conflicted }
    private func checkable(_ keys: [Key]) -> [Key] { keys.filter { !isConflicted($0) } }
    private var chosenCount: Int { allKeys.count { check($0) != .none } }
    /// Whether all these go in whole: some do, or part of one, shows as mixed on the group's checkbox.
    private func groupState(_ keys: [Key]) -> (any: Bool, all: Bool) {
        let checks = checkable(keys).map(check)
        return (checks.contains { $0 != .none }, !checks.isEmpty && checks.allSatisfy { $0 == .whole })
    }
    /// Checks or clears these whole, dropping any hunks picked in them.
    private func choose(_ keys: [Key], _ on: Bool) {
        for key in checkable(keys) {
            partial[key] = nil
            if on { included.insert(key) } else { included.remove(key) }
        }
    }
    /// The repositories with something checked.
    private var chosenRoots: [String] { roots.filter { root in keys(root).contains { check($0) != .none } } }
    private var canAmend: Bool { chosenRoots.count <= 1 }
    /// Amend changes one repository's last commit: files checked in another one don't go with it.
    private var amendFits: Bool { !amend || (amendTarget != nil && chosenRoots.allSatisfy { $0 == amendTarget }) }
    private var canCommit: Bool {
        !working && !loading && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (chosenCount > 0 || amend) && amendFits
    }

    private func name(_ root: String) -> String { (root as NSString).lastPathComponent }
    private func branch(_ root: String?) -> String {
        root == git.root ? git.state.branch ?? "HEAD" : root.flatMap { git.summaries[$0]?.branch } ?? "HEAD"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal").font(.title2).foregroundStyle(StudioColor.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Commit").font(.title3.weight(.semibold))
                    Group {
                        if isMulti {
                            Text("\(roots.count) repositories with changes; one message, a commit in each with files checked")
                        } else {
                            Text(verbatim: "\((roots.first ?? git.root).map(name) ?? "") · \(branch(roots.first ?? git.root))")
                        }
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
            Divider()
            HSplitView {
                // The list takes what its names need and no more: the hunks have the rest of the window.
                fileList.frame(minWidth: 220, idealWidth: 300, maxWidth: 420)
                hunks.frame(minWidth: 400, maxWidth: .infinity)
            }
            // Nothing is changed while the commits are made: they are made from what was chosen when it began.
            .disabled(working)
            Divider()
            composer
        }
        // Small enough for a small screen, a larger text size or windows side by side (@architect, 2026-12-15).
        .frame(minWidth: 640, idealWidth: 1100, maxWidth: .infinity, minHeight: 460, idealHeight: 760, maxHeight: .infinity)
        // Opens at its ideal size, not its least: a sheet takes the least it may be (it opened 640 wide).
        .presentationSizing(.fitted)
        .task { await load() }
        .alert(naming?.old == nil ? "New Changelist" : "Rename Changelist", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { naming in
            TextField("Name", text: $listName)
            Button(naming.old == nil ? "Create" : "Rename") {
                let name = listName
                if let old = naming.old { update(naming.root) { $0.rename(old, to: name) } }
                else if naming.moving.isEmpty { update(naming.root) { $0.add(name) } }
                else { move(naming.moving, to: name, in: naming.root) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: shown) { await loadPatch() }
    }

    // MARK: Files

    private var fileList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                GroupCheckbox(state: groupState(allKeys), set: { all in included = all ? Set(checkable(allKeys)) : []; partial = [:] }) {
                    Text("\(chosenCount) of \(allKeys.count) files").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Read the changes again")
                    .accessibilityLabel("Refresh")
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .studioGlassBar()
            List(selection: $shown) {
                if isMulti {
                    ForEach(roots, id: \.self) { root in
                        Section {
                            repositoryFiles(root, withHeaders: true)
                        } header: {
                            repositoryHeader(root)
                        }
                    }
                } else if let root = roots.first {
                    repositoryFiles(root, withHeaders: false)
                }
            }
            .contextMenu {
                if !isMulti, let root = roots.first {
                    Button("New Changelist…") { listName = ""; naming = NamingList(root: root, old: nil, moving: []) }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay {
                if loading { ProgressView() } else if allKeys.isEmpty {
                    Text("Nothing to commit: the working copy is clean.").foregroundStyle(.secondary).padding()
                }
            }
        }
    }

    /// A repository's files by changelist: under section headers alone, under header rows inside a repository's section.
    @ViewBuilder private func repositoryFiles(_ root: String, withHeaders inside: Bool) -> some View {
        let lists = changelists[root] ?? GitChangelists()
        let groups = lists.grouped(files[root] ?? [])
        ForEach(groups, id: \.list) { group in
            if groups.count > 1 {
                if inside {
                    listHeader(group.list, files: group.files, in: root).selectionDisabled()
                    ForEach(group.files) { file in fileRow(file, in: root).tag(Key(root: root, path: file.path)) }
                } else {
                    Section {
                        ForEach(group.files) { file in fileRow(file, in: root).tag(Key(root: root, path: file.path)) }
                    } header: {
                        listHeader(group.list, files: group.files, in: root)
                    }
                }
            } else {
                ForEach(group.files) { file in fileRow(file, in: root).tag(Key(root: root, path: file.path)) }
            }
        }
    }

    private func repositoryHeader(_ root: String) -> some View {
        let all = keys(root)
        let chosen = all.count { check($0) != .none }
        return HStack(spacing: 6) {
            GroupCheckbox(state: groupState(all), set: { choose(all, $0) }) {
                HStack(spacing: 5) {
                    Image(systemName: "shippingbox").foregroundStyle(StudioColor.accent)
                    Text(verbatim: name(root)).fontWeight(.semibold)
                    if let branch = git.summaries[root]?.branch {
                        Text(verbatim: branch).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .disabled(all.isEmpty)
            Spacer()
            Text(verbatim: "\(chosen)/\(all.count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
        }
        .contextMenu {
            Button("New Changelist…") { listName = ""; naming = NamingList(root: root, old: nil, moving: []) }
        }
    }

    private func fileRow(_ file: ChangedFile, in root: String) -> some View {
        let name = (file.path as NSString).lastPathComponent
        let folder = (file.path as NSString).deletingLastPathComponent
        let key = Key(root: root, path: file.path)
        let state = check(key)
        let lists = changelists[root] ?? GitChangelists()
        return HStack(spacing: 6) {
            Button {
                if state == .none { included.insert(key) } else { included.remove(key) }
                partial[key] = nil
            } label: {
                Image(systemName: state == .whole ? "checkmark.square.fill" : state == .part ? "minus.square.fill" : "square")
                    .foregroundStyle(state == .none ? Color.secondary : StudioColor.accent)
            }
            .buttonStyle(.borderless)
            .disabled(file.kind == .conflicted)
            .help(state == .part ? "Part of the file goes in: the hunks checked on the right" : "Include in the commit")
            FileIcon(fileName: name)
            Text(verbatim: name).lineLimit(1)
            Text(verbatim: folder).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
            Spacer(minLength: 4)
            Text(verbatim: file.letter).font(.code(-2).weight(.bold)).foregroundStyle(file.kind.color)
        }
        .font(.callout)
        .padding(.leading, isMulti ? 8 : 0)
        .contextMenu {
            Menu("Move to Changelist") {
                ForEach(lists.lists) { list in
                    Button(list.name) { move([file.path], to: list.name, in: root) }
                        .disabled(lists.list(of: file.path) == list.name)
                }
                Divider()
                Button("New Changelist…") { listName = ""; naming = NamingList(root: root, old: nil, moving: [file.path]) }
            }
        }
    }

    private func listHeader(_ name: String, files: [ChangedFile], in root: String) -> some View {
        let keys = files.map { Key(root: root, path: $0.path) }
        let lists = changelists[root] ?? GitChangelists()
        return HStack(spacing: 6) {
            GroupCheckbox(state: groupState(keys), set: { choose(keys, $0) }) {
                Text(verbatim: name).fontWeight(.semibold)
            }
            .disabled(keys.isEmpty)
            if lists.active == name {
                Text("active").font(.caption2).foregroundStyle(StudioColor.accent)
                    .padding(.horizontal, 4).background(Capsule().fill(StudioColor.accent.opacity(0.15)))
            }
            Spacer()
            Text(verbatim: "\(files.count)").foregroundStyle(.tertiary)
        }
        .font(isMulti ? .callout : nil)
        .padding(.leading, isMulti ? 4 : 0)
        .contextMenu {
            Button("Set Active") { update(root) { $0.activate(name) } }.disabled(lists.active == name)
            Button("Rename…") { listName = name; naming = NamingList(root: root, old: name, moving: []) }
            Button("Remove", role: .destructive) { update(root) { $0.remove(name) } }.disabled(lists.lists.count < 2)
            Divider()
            Button("New Changelist…") { listName = ""; naming = NamingList(root: root, old: nil, moving: []) }
        }
    }

    private func move(_ paths: [String], to name: String, in root: String) {
        update(root) { $0.move(paths, to: name) }
    }

    /// Changes a repository's changelists and keeps them there.
    private func update(_ root: String, _ change: (inout GitChangelists) -> Void) {
        var lists = changelists[root] ?? GitChangelists()
        change(&lists)
        changelists[root] = lists
        guard let repository = git.repository(at: root) else { return }
        let saved = lists
        Task { do { try await repository.save(saved) } catch { actionError = error.localizedDescription } }
    }

    // MARK: Hunks

    @ViewBuilder private var hunks: some View {
        if let key = shown, let patch = patches[key] {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    FileIcon(fileName: (key.path as NSString).lastPathComponent)
                    if isMulti { Text(verbatim: name(key.root)).font(.callout).foregroundStyle(.secondary) }
                    Text(verbatim: key.path).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if !patch.isBinary && patch.hunks.count > 1 {
                        Text("\(chosenHunks(key, patch).count) of \(patch.hunks.count) hunks").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .studioGlassBar()
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                if patch.isBinary || patch.hunks.isEmpty {
                    Text(patch.isBinary ? "A binary file: it goes in whole." : "No changes in the text: it goes in whole.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Long lines wrap: the pane is narrow, and a line running past its edge reads as cut off.
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(patch.hunks) { hunk in
                                hunkView(hunk, key: key, patch: patch)
                            }
                        }
                        .padding(.trailing, 10)
                        .padding(.bottom, 8)
                    }
                }
            }
        } else if let key = shown, let problem = patchErrors[key] {
            VStack(spacing: 10) {
                Label { Text(verbatim: problem).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
                Button("Retry") {
                    patchErrors[key] = nil
                    Task { await loadPatch() }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(shown == nil ? "Pick a file to choose what of it goes in." : "Loading…")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func hunkView(_ hunk: FilePatch.Hunk, key: Key, patch: FilePatch) -> some View {
        let chosen = chosenHunks(key, patch).contains(hunk.id)
        return VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: Binding(get: { chosen }, set: { setHunk(hunk.id, $0, key: key, patch: patch) })) {
                Text(verbatim: "@@ −\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@\(hunk.context)")
                    .font(.code(-2))
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            .disabled(isConflicted(key))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.accent.opacity(chosen ? 0.10 : 0.03))
            ForEach(Array(hunk.lines.dropFirst().enumerated()), id: \.offset) { _, line in
                DiffRow(line: line, runs: nil, wraps: true)
            }
            .opacity(chosen ? 1 : 0.45)
        }
        .padding(.top, 6)
    }

    private func chosenHunks(_ key: Key, _ patch: FilePatch) -> Set<Int> {
        if included.contains(key) { return Set(patch.hunks.map(\.id)) }
        return partial[key] ?? []
    }

    private func setHunk(_ id: Int, _ on: Bool, key: Key, patch: FilePatch) {
        guard !isConflicted(key) else { return }
        var chosen = chosenHunks(key, patch)
        if on { chosen.insert(id) } else { chosen.remove(id) }
        if chosen.count == patch.hunks.count {
            included.insert(key)
            partial[key] = nil
        } else {
            included.remove(key)
            partial[key] = chosen
        }
    }

    // MARK: Message

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $message)
                    .disabled(working)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                if message.isEmpty {
                    Text("Commit message: a short summary, then a blank line and the details")
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 72)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(StudioColor.hairline))
            ForEach([actionError, loadError].compactMap { $0 }, id: \.self) { error in
                Label { Text(verbatim: error).textSelection(.enabled).lineLimit(8) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
            }
            if amend, let amendTarget {
                // Whose last commit changes, said before it does.
                Label {
                    Text("Amends \(name(amendTarget)) on \(branch(amendTarget)): \(amendSubject ?? "…")").lineLimit(1).truncationMode(.tail)
                } icon: { Image(systemName: "pencil") }
                .font(.caption)
                .foregroundStyle(amendFits ? Color.secondary : StudioColor.failure)
                .help(amendFits ? Text(verbatim: "") : Text("Files are checked in another repository: Amend changes only this one’s last commit"))
            }
            HStack(spacing: 12) {
                Toggle("Amend the last commit", isOn: $amend)
                    .toggleStyle(.checkbox)
                    .disabled(!canAmend || working)
                    .help(canAmend ? LocalizedStringKey("Change the last commit instead of making a new one") : LocalizedStringKey("Amend works in one repository at a time"))
                    .onChange(of: amend) {
                        guard amend else { amendTarget = nil; amendSubject = nil; return }
                        let root = chosenRoots.first ?? git.root ?? roots.first
                        amendTarget = root
                        amendSubject = nil
                        guard let root, let repository = git.repository(at: root) else { return }
                        Task {
                            let last = (try? await repository.lastMessage()) ?? ""
                            guard amend, amendTarget == root else { return }
                            amendSubject = last.split(separator: "\n").first.map(String.init) ?? ""
                            // What the user typed meanwhile stays: only an empty message takes the last one.
                            if message.isEmpty { message = last }
                        }
                    }
                if chosenRoots.count > 1 {
                    Text("\(chosenRoots.count) commits, one per repository").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button(chosenRoots.count > 1 ? LocalizedStringKey("Commit and Push") : LocalizedStringKey("Commit and Push…")) { Task { await commit(thenPush: true) } }
                    .disabled(!canCommit)
                    .help(chosenRoots.count > 1 ? LocalizedStringKey("Each repository goes to the branch it tracks; a new branch to one of its own name on the remote, tracked from then on")
                                                   : LocalizedStringKey("Commit, then choose where to push"))
                Button(amend ? LocalizedStringKey("Amend Commit") : chosenRoots.count > 1 ? LocalizedStringKey("Commit \(chosenRoots.count) Repositories") : LocalizedStringKey("Commit")) { Task { await commit(thenPush: false) } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glassProminent)
                    .disabled(!canCommit)
            }
        }
        .padding(14)
    }

    // MARK: Work

    private func load() async {
        let ticket = reads.begin()
        loading = true
        defer { if reads.isLatest(ticket) { loading = false } }
        let opened = git.root
        // Every repository is read: the counts the project keeps may not be in yet when the window opens.
        let listed = git.roots
        var read: [String: (files: [ChangedFile], lists: GitChangelists)] = [:]
        var failures: [String] = []
        await withTaskGroup(of: (String, Result<([ChangedFile], GitChangelists), Error>).self) { group in
            for root in listed {
                // Out of reach is a failure said, not a repository left out as if it were clean.
                guard let repository = git.repository(at: root) else {
                    failures.append("\(name(root)): \(String(localized: "the repository can’t be reached"))")
                    continue
                }
                group.addTask {
                    do {
                        let files = try await repository.changedFiles()
                        // A clean repository's changelists are left as they are.
                        if files.isEmpty { return (root, .success((files, GitChangelists()))) }
                        let saved = await repository.changelists()
                        var lists = saved
                        lists.prune(keeping: Set(files.map(\.path)))
                        if lists != saved { try? await repository.save(lists) }
                        return (root, .success((files, lists)))
                    } catch {
                        return (root, .failure(error))
                    }
                }
            }
            for await (root, result) in group {
                switch result {
                case .success(let (files, lists)): read[root] = (files, lists)
                case .failure(let error): failures.append("\(name(root)): \(error.localizedDescription)")
                }
            }
        }
        // A newer read began meanwhile (Refresh pressed again): its answer is the one shown.
        guard reads.isLatest(ticket) else { return }
        // The repository opened first, unless it is clean and others are not; then the others with changes.
        let changed = listed.filter { !(read[$0]?.files.isEmpty ?? true) }
        roots = changed.contains(where: { $0 != opened }) ? changed.filter { $0 == opened } + changed.filter { $0 != opened }
                                                         : listed.filter { $0 == opened }
        let before = files
        files = read.mapValues(\.files)
        changelists = read.mapValues(\.lists)
        if !loadedOnce {
            // In the repository listed first: what the user staged, if anything; otherwise the active changelist's
            // changes to files git knows. Others start unchecked.
            loadedOnce = true
            included = []
            if let first = roots.first, let entry = read[first] {
                let staged = entry.files.filter { $0.isStaged && $0.kind != .conflicted }
                let active = entry.files.filter { entry.lists.list(of: $0.path) == entry.lists.active && $0.kind != .untracked && $0.kind != .conflicted }
                included = Set((staged.isEmpty ? active : staged).map { Key(root: first, path: $0.path) })
            }
            partial = [:]
            patches = [:]
        } else {
            // Read again: what the user checked stays, for files still changed and not in conflict now (a reload threw
            // the prepared commit away, @architect 2026-12-15). Hunks picked stay while the file's changes are the same.
            let present = Set(allKeys.filter { !isConflicted($0) })
            included = included.intersection(present)
            // Only the files with hunks picked are read again, side by side: those merely looked at are read when shown
            // again — reading every one looked at, one after another, slowed a reload over SSH (@architect, 2026-12-15).
            let recheck = partial.keys.filter { key in
                partial[key]?.isEmpty == false && present.contains(key) && file(key) == before[key.root]?.first(where: { $0.path == key.path }) && patches[key] != nil
            }
            var kept: [Key: FilePatch] = [:]
            await withTaskGroup(of: (Key, FilePatch?).self) { group in
                for key in recheck {
                    guard let file = file(key), let repository = git.repository(at: key.root), let patch = patches[key] else { continue }
                    group.addTask { (key, (try? await repository.patch(of: file)) == patch ? patch : nil) }
                }
                for await (key, patch) in group { if let patch { kept[key] = patch } }
            }
            guard reads.isLatest(ticket) else { return }
            patchErrors = [:]
            partial = partial.filter { kept[$0.key] != nil }
            patches = kept
        }
        if shown == nil || !allKeys.contains(where: { $0 == shown }) { shown = allKeys.first }
        loadError = failures.isEmpty ? nil : failures.sorted().joined(separator: "\n")
        // The shown file's diff is read again here: `.task(id: shown)` runs only when the file shown changes, and the
        // same file shown after a read stood at "Loading…" (@architect, 2026-12-15).
        await loadPatch()
    }

    private func loadPatch() async {
        guard let key = shown, patches[key] == nil, let file = files[key.root]?.first(where: { $0.path == key.path }),
              let repository = git.repository(at: key.root) else { return }
        do {
            let patch = try await repository.patch(of: file)
            // Another file shown meanwhile, or it changed: that one's read follows.
            guard shown == key, self.file(key) == file else { return }
            patches[key] = patch
            patchErrors[key] = nil
        } catch is CancellationError {
            // Another file picked while this one was read: not a failure, and its own read follows.
        } catch {
            patchErrors[key] = error.localizedDescription
        }
    }

    /// The parts of a repository's commit: whole files and the chosen hunks of others.
    private func parts(_ root: String) -> [CommitPart] {
        (files[root] ?? []).compactMap { file in
            let key = Key(root: root, path: file.path)
            switch check(key) {
            case .none: return nil
            case .whole: return CommitPart(file: file)
            case .part: return patches[key]?.keeping(partial[key] ?? []).map { CommitPart(file: file, patch: $0) }
            }
        }
    }

    private func commit(thenPush: Bool) async {
        guard !working else { return }
        // The plan, fixed before the first commit begins: each repository's parts, the message and Amend. The window
        // changing meanwhile changes none of the commits (@architect, 2026-12-15).
        let amending = amend
        let targets = amending ? [amendTarget].compactMap { $0 } : chosenRoots
        let plan = targets.map { (root: $0, parts: parts($0)) }
        let message = message
        let multi = targets.count > 1
        guard !plan.isEmpty else { return }
        working = true
        // Until all is done, the reads after the commits too: a second Commit pressed meanwhile made the commits again.
        defer { working = false }
        actionError = nil
        var committed: [String] = []
        var failures: [String] = []
        for step in plan {
            // A repository out of reach is a failure said, not one passed over: the window closed as if all went in
            // (@architect, 2026-12-15).
            guard let repository = git.repository(at: step.root) else {
                failures.append(String(localized: "\(name(step.root)): not committed — the repository can’t be reached"))
                continue
            }
            do {
                try await repository.commit(step.parts, message: message, amend: amending)
                committed.append(step.root)
            } catch let error as GitRepository.IndexNotSynced {
                // Committed: the commit stands, and isn't made again.
                committed.append(step.root)
                failures.append("\(name(step.root)): \(error.localizedDescription)")
            } catch {
                failures.append("\(name(step.root)): \(error.localizedDescription)")
            }
        }
        if thenPush, multi {
            for root in committed {
                guard let repository = git.repository(at: root) else {
                    failures.append(String(localized: "\(name(root)): committed, not pushed — the repository can’t be reached"))
                    continue
                }
                do {
                    // A new branch, tracking nothing yet, goes to the remote under its own name and tracks it from then on
                    // (`push -u`): it stopped here before (the user, 2026-12-14).
                    guard let target = try await repository.pushTarget() else {
                        failures.append(String(localized: "\(name(root)): committed, not pushed — the repository has no remote"))
                        continue
                    }
                    try await repository.push(to: target)
                } catch {
                    failures.append(String(localized: "\(name(root)): committed, the push failed — \(error.localizedDescription)"))
                }
            }
        }
        await git.reload()
        if failures.isEmpty {
            done()
            if thenPush, !multi {
                // Push goes from the repository committed in, which may not be the one the page shows.
                if let target = targets.first, git.root != target { git.root = target }
                push()
            }
        } else {
            // What went in stays in; the window shows what didn't and lists what is left. The reason stays shown after
            // the changes are read again.
            if !committed.isEmpty { amend = false }
            actionError = failures.joined(separator: "\n")
            await load()
        }
    }
}

/// A checkbox for a group: checked when all of it is chosen, a dash when some is, empty when none. Clicking it
/// chooses all, or none when all was.
private struct GroupCheckbox<Label: View>: View {
    let state: (any: Bool, all: Bool)
    let set: @MainActor (Bool) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        // A toggle over two sources shows mixed when they differ: "some is chosen" and "all is".
        let sources = [Binding(get: { state.any }, set: set), Binding(get: { state.all }, set: set)]
        Toggle(sources: sources, isOn: \.self, label: label)
            .toggleStyle(.checkbox)
    }
}
