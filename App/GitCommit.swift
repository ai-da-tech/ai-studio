import Environments
import StudioArt
import SwiftUI

/// JetBrains' Commit window: the changed files with a check each, the chosen file's hunks with a check each for
/// committing part of it, the message, Amend, and Commit or Commit and Push. What the user staged elsewhere
/// stays staged: the commit is built in an index of its own.
struct CommitSheet: View {
    let git: ProjectGit
    let done: () -> Void
    /// Opens Push once the commit is made.
    let push: () -> Void
    /// How many files each repository has changed, by its root, for the repository picker.
    var changes: [String: Int] = [:]

    @State private var files: [ChangedFile] = []
    /// Files going in whole.
    @State private var included = Set<String>()
    /// Files going in part: the hunks chosen.
    @State private var partial: [String: Set<Int>] = [:]
    @State private var patches: [String: FilePatch] = [:]
    @State private var shown: String?
    @State private var message = ""
    @State private var amend = false
    @State private var loading = true
    @State private var working = false
    @State private var error: String?
    @State private var changelists = GitChangelists()
    /// The changelist being named: a new one (nil inside) or one renamed.
    @State private var naming: NamingList?
    @State private var listName = ""

    private struct NamingList: Identifiable {
        let old: String?
        /// Files to move into a new list.
        let moving: [String]
        var id: String { old ?? "new" }
    }

    private enum Check { case none, part, whole }

    private func check(_ path: String) -> Check {
        if included.contains(path) { return .whole }
        return partial[path].map { $0.isEmpty ? .none : .part } ?? .none
    }

    private var chosenCount: Int { files.count { check($0.path) != .none } }
    private var canCommit: Bool {
        !working && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (chosenCount > 0 || amend)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal").font(.title2).foregroundStyle(StudioColor.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Commit").font(.title3.weight(.semibold))
                    Text(verbatim: "\(git.root.map { ($0 as NSString).lastPathComponent } ?? "") · \(git.state.branch ?? "HEAD")")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if git.roots.count > 1 {
                    Picker("Repository", selection: Binding(get: { git.root ?? "" }, set: { git.root = $0 })) {
                        ForEach(git.roots, id: \.self) { root in
                            let count = changes[root] ?? 0
                            Text(verbatim: (root as NSString).lastPathComponent
                                 + (git.summaries[root]?.branch.map { " · \($0)" } ?? "")
                                 + (count > 0 ? " — " + String(localized: "\(count) changed") : ""))
                                .tag(root)
                        }
                    }
                    .help("The repository to commit to; each with its branch and how many files it changed")
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
            Divider()
            HSplitView {
                fileList.frame(minWidth: 260, idealWidth: 320, maxWidth: 480)
                hunks.frame(minWidth: 420, maxWidth: .infinity)
            }
            Divider()
            composer
        }
        .frame(minWidth: 980, idealWidth: 1100, minHeight: 640, idealHeight: 760)
        .task(id: git.root) { await load() }
        .alert(naming?.old == nil ? "New Changelist" : "Rename Changelist", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { naming in
            TextField("Name", text: $listName)
            Button(naming.old == nil ? "Create" : "Rename") {
                let name = listName
                if let old = naming.old { update { $0.rename(old, to: name) } }
                else if naming.moving.isEmpty { update { $0.add(name) } }
                else { move(naming.moving, to: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: shown) { await loadPatch() }
    }

    // MARK: Files

    private var fileList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Toggle(isOn: Binding(get: { !files.isEmpty && chosenCount == files.count },
                                     set: { all in included = all ? Set(files.map(\.path)) : []; partial = [:] })) {
                    Text("\(chosenCount) of \(files.count) files").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
                Spacer()
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Read the changes again")
                    .accessibilityLabel("Refresh")
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            List(selection: $shown) {
                let groups = changelists.grouped(files)
                ForEach(groups, id: \.list) { group in
                    if groups.count > 1 {
                        Section {
                            ForEach(group.files) { file in fileRow(file).tag(file.path) }
                        } header: {
                            listHeader(group.list, files: group.files)
                        }
                    } else {
                        ForEach(group.files) { file in fileRow(file).tag(file.path) }
                    }
                }
            }
            .contextMenu {
                Button("New Changelist…") { listName = ""; naming = NamingList(old: nil, moving: []) }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay {
                if loading { ProgressView() } else if files.isEmpty {
                    Text("Nothing to commit: the working copy is clean.").foregroundStyle(.secondary).padding()
                }
            }
        }
    }

    private func fileRow(_ file: ChangedFile) -> some View {
        let name = (file.path as NSString).lastPathComponent
        let folder = (file.path as NSString).deletingLastPathComponent
        let state = check(file.path)
        return HStack(spacing: 6) {
            Button {
                if state == .none { included.insert(file.path) } else { included.remove(file.path) }
                partial[file.path] = nil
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
            Text(verbatim: file.letter).font(.caption.monospaced().weight(.bold)).foregroundStyle(file.kind.color)
        }
        .font(.callout)
        .contextMenu {
            Menu("Move to Changelist") {
                ForEach(changelists.lists) { list in
                    Button(list.name) { move([file.path], to: list.name) }
                        .disabled(changelists.list(of: file.path) == list.name)
                }
                Divider()
                Button("New Changelist…") { listName = ""; naming = NamingList(old: nil, moving: [file.path]) }
            }
        }
    }

    private func listHeader(_ name: String, files: [ChangedFile]) -> some View {
        let chosen = files.count { check($0.path) != .none }
        return HStack(spacing: 6) {
            Toggle(isOn: Binding(get: { !files.isEmpty && chosen == files.count }, set: { on in
                for file in files {
                    partial[file.path] = nil
                    if on { included.insert(file.path) } else { included.remove(file.path) }
                }
            })) {
                Text(verbatim: name).fontWeight(.semibold)
            }
            .toggleStyle(.checkbox)
            .disabled(files.isEmpty)
            if changelists.active == name {
                Text("active").font(.caption2).foregroundStyle(StudioColor.accent)
                    .padding(.horizontal, 4).background(Capsule().fill(StudioColor.accent.opacity(0.15)))
            }
            Spacer()
            Text(verbatim: "\(files.count)").foregroundStyle(.tertiary)
        }
        .contextMenu {
            Button("Set Active") { update { $0.activate(name) } }.disabled(changelists.active == name)
            Button("Rename…") { listName = name; naming = NamingList(old: name, moving: []) }
            Button("Remove", role: .destructive) { update { $0.remove(name) } }.disabled(changelists.lists.count < 2)
            Divider()
            Button("New Changelist…") { listName = ""; naming = NamingList(old: nil, moving: []) }
        }
    }

    private func move(_ paths: [String], to name: String) {
        update { $0.move(paths, to: name) }
    }

    /// Changes the changelists and keeps them in the repository.
    private func update(_ change: (inout GitChangelists) -> Void) {
        change(&changelists)
        let lists = changelists
        guard let repository = git.repository else { return }
        Task { do { try await repository.save(lists) } catch { self.error = error.localizedDescription } }
    }

    // MARK: Hunks

    @ViewBuilder private var hunks: some View {
        if let path = shown, let patch = patches[path] {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    FileIcon(fileName: (path as NSString).lastPathComponent)
                    Text(verbatim: path).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if !patch.isBinary && patch.hunks.count > 1 {
                        Text("\(chosenHunks(path, patch).count) of \(patch.hunks.count) hunks").font(.caption).foregroundStyle(.secondary)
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
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(patch.hunks) { hunk in
                                hunkView(hunk, path: path, patch: patch)
                            }
                        }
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

    private func hunkView(_ hunk: FilePatch.Hunk, path: String, patch: FilePatch) -> some View {
        let chosen = chosenHunks(path, patch).contains(hunk.id)
        return VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: Binding(get: { chosen }, set: { setHunk(hunk.id, $0, path: path, patch: patch) })) {
                Text(verbatim: "@@ −\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@\(hunk.context)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.accent.opacity(chosen ? 0.10 : 0.03))
            ForEach(Array(hunk.lines.dropFirst().enumerated()), id: \.offset) { _, line in
                DiffRow(line: line, runs: nil)
            }
            .opacity(chosen ? 1 : 0.45)
        }
        .padding(.top, 6)
    }

    private func chosenHunks(_ path: String, _ patch: FilePatch) -> Set<Int> {
        if included.contains(path) { return Set(patch.hunks.map(\.id)) }
        return partial[path] ?? []
    }

    private func setHunk(_ id: Int, _ on: Bool, path: String, patch: FilePatch) {
        var chosen = chosenHunks(path, patch)
        if on { chosen.insert(id) } else { chosen.remove(id) }
        if chosen.count == patch.hunks.count {
            included.insert(path)
            partial[path] = nil
        } else {
            included.remove(path)
            partial[path] = chosen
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
                Label { Text(verbatim: error).textSelection(.enabled).lineLimit(6) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
            }
            HStack(spacing: 12) {
                Toggle("Amend the last commit", isOn: $amend)
                    .toggleStyle(.checkbox)
                    .onChange(of: amend) {
                        guard amend, message.isEmpty, let repository = git.repository else { return }
                        Task { message = (try? await repository.lastMessage()) ?? "" }
                    }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button("Commit and Push…") { Task { await commit(thenPush: true) } }
                    .disabled(!canCommit)
                Button(amend ? "Amend Commit" : "Commit") { Task { await commit(thenPush: false) } }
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
        guard let repository = git.repository else { return }
        do {
            files = try await repository.changedFiles()
            let saved = await repository.changelists()
            var lists = saved
            lists.prune(keeping: Set(files.map(\.path)))
            if lists != saved { try? await repository.save(lists) }
            changelists = lists
            let staged = files.filter(\.isStaged)
            // What the user staged, if anything; otherwise the active changelist's changes to files git knows.
            let active = files.filter { lists.list(of: $0.path) == lists.active && $0.kind != .untracked && $0.kind != .conflicted }
            included = Set((staged.isEmpty ? active : staged).map(\.path))
            partial = [:]
            patches = [:]
            if shown == nil || !files.contains(where: { $0.path == shown }) { shown = files.first?.path }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadPatch() async {
        guard let path = shown, patches[path] == nil, let file = files.first(where: { $0.path == path }), let repository = git.repository else { return }
        do { patches[path] = try await repository.patch(of: file) } catch { self.error = error.localizedDescription }
    }

    private func commit(thenPush: Bool) async {
        guard let repository = git.repository else { return }
        var parts: [CommitPart] = []
        for file in files {
            switch check(file.path) {
            case .none: continue
            case .whole: parts.append(CommitPart(file: file))
            case .part:
                guard let patch = patches[file.path]?.keeping(partial[file.path] ?? []) else { continue }
                parts.append(CommitPart(file: file, patch: patch))
            }
        }
        working = true
        error = nil
        do {
            try await repository.commit(parts, message: message, amend: amend)
            working = false
            done()
            await git.refresh()
            git.changed()
            if thenPush { push() }
        } catch {
            working = false
            self.error = error.localizedDescription
        }
    }
}
