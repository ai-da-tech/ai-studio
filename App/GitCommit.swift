import Environments
import StudioArt
import SwiftUI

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
    @State private var error: String?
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
    private var chosenCount: Int { allKeys.count { check($0) != .none } }
    /// Whether all these go in whole: some do, or part of one, shows as mixed on the group's checkbox.
    private func groupState(_ keys: [Key]) -> (any: Bool, all: Bool) {
        let checks = keys.map(check)
        return (checks.contains { $0 != .none }, !checks.isEmpty && checks.allSatisfy { $0 == .whole })
    }
    /// Checks or clears these whole, dropping any hunks picked in them.
    private func choose(_ keys: [Key], _ on: Bool) {
        for key in keys {
            partial[key] = nil
            if on { included.insert(key) } else { included.remove(key) }
        }
    }
    /// The repositories with something checked.
    private var chosenRoots: [String] { roots.filter { root in keys(root).contains { check($0) != .none } } }
    private var canAmend: Bool { chosenRoots.count <= 1 }
    private var canCommit: Bool {
        !working && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (chosenCount > 0 || amend) && (!amend || canAmend)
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
                fileList.frame(minWidth: 280, idealWidth: 340, maxWidth: 520)
                hunks.frame(minWidth: 420, maxWidth: .infinity)
            }
            Divider()
            composer
        }
        .frame(minWidth: 980, idealWidth: 1100, minHeight: 640, idealHeight: 760)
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
                GroupCheckbox(state: groupState(allKeys), set: { all in included = all ? Set(allKeys) : []; partial = [:] }) {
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
        Task { do { try await repository.save(saved) } catch { self.error = error.localizedDescription } }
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
            .frame(height: 96)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(StudioColor.hairline))
            if let error {
                Label { Text(verbatim: error).textSelection(.enabled).lineLimit(8) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
            }
            HStack(spacing: 12) {
                Toggle("Amend the last commit", isOn: $amend)
                    .toggleStyle(.checkbox)
                    .disabled(!canAmend)
                    .help(canAmend ? LocalizedStringKey("Change the last commit instead of making a new one") : LocalizedStringKey("Amend works in one repository at a time"))
                    .onChange(of: amend) {
                        guard amend, message.isEmpty, let root = chosenRoots.first ?? roots.first ?? git.root, let repository = git.repository(at: root) else { return }
                        Task { message = (try? await repository.lastMessage()) ?? "" }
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
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCommit)
            }
        }
        .padding(14)
    }

    // MARK: Work

    private func load() async {
        loading = true
        defer { loading = false }
        let opened = git.root
        // Every repository is read: the counts the project keeps may not be in yet when the window opens.
        let listed = git.roots
        var read: [String: (files: [ChangedFile], lists: GitChangelists)] = [:]
        var failures: [String] = []
        await withTaskGroup(of: (String, Result<([ChangedFile], GitChangelists), Error>).self) { group in
            for root in listed {
                guard let repository = git.repository(at: root) else { continue }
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
        // The repository opened first, unless it is clean and others are not; then the others with changes.
        let changed = listed.filter { !(read[$0]?.files.isEmpty ?? true) }
        roots = changed.contains(where: { $0 != opened }) ? changed.filter { $0 == opened } + changed.filter { $0 != opened }
                                                         : listed.filter { $0 == opened }
        files = read.mapValues(\.files)
        changelists = read.mapValues(\.lists)
        // In the repository listed first: what the user staged, if anything; otherwise the active changelist's changes to
        // files git knows. Others start unchecked.
        included = []
        if let first = roots.first, let entry = read[first] {
            let staged = entry.files.filter(\.isStaged)
            let active = entry.files.filter { entry.lists.list(of: $0.path) == entry.lists.active && $0.kind != .untracked && $0.kind != .conflicted }
            included = Set((staged.isEmpty ? active : staged).map { Key(root: first, path: $0.path) })
        }
        partial = [:]
        patches = [:]
        if shown == nil || !allKeys.contains(where: { $0 == shown }) { shown = allKeys.first }
        error = failures.isEmpty ? nil : failures.sorted().joined(separator: "\n")
    }

    private func loadPatch() async {
        guard let key = shown, patches[key] == nil, let file = files[key.root]?.first(where: { $0.path == key.path }),
              let repository = git.repository(at: key.root) else { return }
        do { patches[key] = try await repository.patch(of: file) } catch { self.error = error.localizedDescription }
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
        // Amend with nothing checked changes the message of the repository listed first.
        let targets = amend && chosenRoots.isEmpty ? [roots.first ?? git.root].compactMap { $0 } : chosenRoots
        let multi = targets.count > 1
        working = true
        error = nil
        var committed: [String] = []
        var failures: [String] = []
        for root in targets {
            guard let repository = git.repository(at: root) else { continue }
            do {
                try await repository.commit(parts(root), message: message, amend: amend)
                committed.append(root)
            } catch {
                failures.append("\(name(root)): \(error.localizedDescription)")
            }
        }
        if thenPush, multi {
            for root in committed {
                guard let repository = git.repository(at: root) else { continue }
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
        working = false
        await git.reload()
        if failures.isEmpty {
            done()
            if thenPush, !multi {
                // Push goes from the repository committed in, which may not be the one the page shows.
                if let target = targets.first, git.root != target { git.root = target }
                push()
            }
        } else {
            // What went in stays in; the window shows what didn't and lists what is left.
            error = failures.joined(separator: "\n")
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
