import CodeEditing
import Environments
import Observation
import StudioArt
import SwiftUI

/// What has changed in the project's repositories on its host, and the diff shown — kept with the workspace
/// and read again after each agent's turn.
@MainActor
@Observable
final class ProjectChanges {
    struct Repository: Identifiable {
        let root: String
        var files: [ChangedFile] = []
        var error: String?
        var id: String { root }
        var name: String { (root as NSString).lastPathComponent }
    }

    struct Shown: Equatable {
        let root: String
        let file: ChangedFile
        var diff: FileDiff?
        var error: String?
        /// The old and the new file's colours, line by line, once worked out.
        var oldColours: [[SyntaxRun]]?
        var newColours: [[SyntaxRun]]?

        /// The file's path on the project's host, as agents' tools take it.
        var fullPath: String {
            (root as NSString).appendingPathComponent(file.path)
        }
    }

    private(set) var repositories: [Repository] = []
    private(set) var isLoading = false
    private(set) var shown: Shown?
    private var host: (any ProjectHost)?
    /// Which host the changes were read on: another one — the project moved to a sandbox, the same folders — starts
    /// with nothing shown rather than the other host's changes.
    @ObservationIgnored private var hostKey = ""
    /// Bumped by each new host: a read still running on the last one is dropped.
    @ObservationIgnored private var generation = 0

    var count: Int { repositories.reduce(0) { $0 + $1.files.count } }

    /// Where to read from, once the repositories' folders on the host are known.
    func configure(host: any ProjectHost, roots: [String]) {
        self.host = host
        let key = String(reflecting: host)
        if key != hostKey {
            hostKey = key
            generation += 1
            repositories = roots.map { Repository(root: $0) }
            shown = nil
            decorations = GitDecorations()
            actionErrors = [:]
            isLoading = false
            readAgain = nil
        } else if repositories.map(\.root) != roots {
            repositories = roots.map { Repository(root: $0) }
        }
        refresh()
    }

    /// The file tree's colours and letters, worked out once per read.
    private(set) var decorations = GitDecorations()
    /// A read asked for while one runs: done once that one ends, so a save just then isn't missed; whether it
    /// reads the shown diff again too.
    private var readAgain: Bool?

    /// Reads the repositories' changes again, and the diff shown; `quietly`, as the tree's periodic read, the diff
    /// only when a file's change came or went.
    func refresh(quietly: Bool = false) {
        guard let host, !repositories.isEmpty else { return }
        guard !isLoading else {
            readAgain = (readAgain ?? false) || !quietly
            return
        }
        isLoading = true
        let generation = generation
        Task {
            let before = repositories.map(\.files)
            var ignored: [String: [String]] = [:]
            // Read into a copy and set once: each repository set alone redrew the project page again.
            var read = repositories
            for index in read.indices {
                let root = read[index].root
                do {
                    read[index].files = try await GitChanges.files(in: root, on: host)
                    read[index].error = nil
                    ignored[root] = (try? await GitChanges.ignored(in: root, on: host)) ?? []
                } catch {
                    read[index].files = []
                    read[index].error = error.localizedDescription
                }
            }
            // Another host meanwhile: its own read runs, this one is dropped.
            guard generation == self.generation else { return }
            // The roots may have changed while reading: then the read is dropped and done again.
            if read.map(\.root) == repositories.map(\.root) {
                if read.map(\.files) != before || read.map(\.error) != repositories.map(\.error) { repositories = read }
            } else {
                readAgain = readAgain ?? true
            }
            // Thousands of ignored paths make the marks: worked out away from the main thread.
            let lists = repositories.map { (root: $0.root, files: $0.files) }
            let marks = await Task.detached(priority: .utility) { GitDecorations(lists, ignored: ignored) }.value
            guard generation == self.generation else { return }
            if marks != decorations { decorations = marks }
            isLoading = false
            if let shown, !all.contains(where: { $0.root == shown.root && $0.file.path == shown.file.path }) {
                // Committed or rolled back: the diff goes on to a file that is still changed, or goes.
                self.shown = nil
                showFirst()
            } else if let shown, !quietly || repositories.map(\.files) != before {
                await load(shown.file, in: shown.root)
            }
            if let again = readAgain {
                readAgain = nil
                refresh(quietly: !again)
            }
        }
    }

    /// Counts the asks to show a diff: the page brings the diff's tab forward on each, the same file's too.
    private(set) var asked = 0

    /// Bumped when the shown diff or its colours change: the diff's text is laid out again on that, not on every
    /// redraw of the page, which compared every line of it.
    private(set) var diffRevision = 0
    /// The file being read for the diff: a click and the list's change of selection both asked for the same one,
    /// so it was read and laid out twice (the user, 2026-12-14: the diff lagged picking files).
    private var reading: String?

    func show(_ file: ChangedFile, in root: String) {
        let key = root + "\u{0}" + file.path
        // Asked twice while it is read — a click and the list's selection — it is read once; but the diff stepped
        // to another file meanwhile comes back.
        guard reading != key || shown?.root != root || shown?.file.path != file.path else { return }
        asked += 1
        // The same file again keeps what is read while it is read anew: no flash of an empty page.
        if shown?.root != root || shown?.file.path != file.path { shown = Shown(root: root, file: file) }
        reading = key
        Task {
            await load(file, in: root)
            if reading == key { reading = nil }
        }
    }

    func closeDiff() {
        shown = nil
    }

    /// The repository Git works with, whose changes the Git page lists and steps through; nil for all of them.
    /// Set by the page from Git's repository: the files and the branch beside the project's name are about one
    /// repository, and its changes were shown with another's (the user, 2026-12-14).
    var scope: String? {
        didSet {
            guard scope != oldValue else { return }
            if let shown, let scope, shown.root != scope { self.shown = nil }
            showFirst()
        }
    }

    /// Every changed file with its repository, in the list's order, of the repository in scope.
    private var all: [(root: String, file: ChangedFile)] {
        repositories.filter { scope == nil || $0.root == scope }.flatMap { repository in repository.files.map { (repository.root, $0) } }
    }

    /// Where the shown file stands among the changed ones, from 0.
    var position: (index: Int, count: Int)? {
        let all = all
        guard let shown, let index = all.firstIndex(where: { $0.root == shown.root && $0.file.path == shown.file.path }) else { return nil }
        return (index, all.count)
    }

    /// The next changed file's diff, or the one before; round from the last to the first.
    func step(_ by: Int) {
        let all = all
        guard let position, all.count > 1 else { return }
        let next = all[(position.index + by + all.count) % all.count]
        shown = Shown(root: next.root, file: next.file)
        Task { await load(next.file, in: next.root) }
    }

    /// With no diff shown, the first changed file's: the Changes side never stands empty while something is changed.
    func showFirst() {
        guard shown == nil, let first = all.first else { return }
        shown = Shown(root: first.root, file: first.file)
        Task { await load(first.file, in: first.root) }
    }

    /// What went wrong with the last stage, unstage or revert, by repository: rolling back files of two at once,
    /// the second's success hid the first's failure (@architect, 2026-12-15).
    private var actionErrors: [String: String] = [:]

    /// What went wrong, each repository's on its own line when there are several.
    var actionError: String? {
        guard !actionErrors.isEmpty else { return nil }
        if actionErrors.count == 1, let only = actionErrors.values.first { return only }
        return actionErrors.sorted { $0.key < $1.key }.map { "\(($0.key as NSString).lastPathComponent): \($0.value)" }.joined(separator: "\n")
    }

    /// The error read, or no longer of interest (a commit went through).
    func dismissActionError() { actionErrors = [:] }

    /// Accepts the shown change into the index, or takes it back out. A file in conflict isn't put in: `git add`
    /// would take it as settled, its conflict markers and all — it is settled on Git's page (Merge…, Yours, Theirs).
    func toggleStaged(_ file: ChangedFile, in root: String) {
        guard file.kind != .conflicted else { return }
        perform(root) { host in
            if file.isStaged { try await GitChanges.unstage(file, in: root, on: host) } else { try await GitChanges.stage(file, in: root, on: host) }
        }
    }

    /// Accepts every change of a repository not accepted yet.
    func stageAll(in root: String) {
        let pending = repositories.first { $0.root == root }?.files.filter { !$0.isStaged && $0.kind != .conflicted } ?? []
        perform(root) { host in
            try await GitChanges.stage(pending, in: root, on: host)
        }
    }

    /// Takes every accepted change of a repository back out of the index.
    func unstageAll(in root: String) {
        let staged = repositories.first { $0.root == root }?.files.filter(\.isStaged) ?? []
        perform(root) { host in
            try await GitChanges.unstage(staged, in: root, on: host)
        }
    }

    /// Puts these files in the commit, or takes them out, in one git call.
    func setStaged(_ staged: Bool, _ files: [ChangedFile], in root: String) {
        let changing = files.filter { $0.isStaged != staged && $0.kind != .conflicted }
        guard !changing.isEmpty else { return }
        perform(root) { host in
            if staged { try await GitChanges.stage(changing, in: root, on: host) } else { try await GitChanges.unstage(changing, in: root, on: host) }
        }
    }

    /// Throws these changes away, one after another: git's index takes one writer at a time.
    func revert(_ files: [ChangedFile], in root: String) {
        if let shown, shown.root == root, files.contains(where: { $0.path == shown.file.path }) { self.shown = nil }
        perform(root) { host in
            for file in files { try await GitChanges.revert(file, in: root, on: host) }
        }
    }

    /// Throws the change away, and the diff with it.
    func revert(_ file: ChangedFile, in root: String) {
        if shown?.root == root, shown?.file.path == file.path { shown = nil }
        perform(root) { host in try await GitChanges.revert(file, in: root, on: host) }
    }

    private func perform(_ root: String, _ action: @escaping (any ProjectHost) async throws -> Void) {
        guard let host else { return }
        Task {
            do {
                try await action(host)
                actionErrors[root] = nil
            } catch {
                actionErrors[root] = error.localizedDescription
            }
            refresh()
        }
    }

    /// Bumped by each read of the diff: of two reads of the same file the newer one is shown, whichever ends last —
    /// an older one ending after it showed the file as it was (@architect, 2026-12-15).
    @ObservationIgnored private var loads = 0

    private func load(_ file: ChangedFile, in root: String) async {
        guard let host else { return }
        loads += 1
        let ticket = loads
        // The file may have been committed or reverted since.
        let current = repositories.first { $0.root == root }?.files.first { $0.path == file.path } ?? file
        do {
            let diff = try await GitChanges.diff(of: current, in: root, on: host)
            guard ticket == loads, shown?.root == root, shown?.file.path == file.path else { return }
            // The periodic read finding the same diff keeps what is drawn and its colours.
            if let before = shown, before.diff == diff, before.oldColours != nil || before.newColours != nil {
                var same = Shown(root: root, file: current, diff: diff)
                same.oldColours = before.oldColours
                same.newColours = before.newColours
                shown = same
                return
            }
            shown = Shown(root: root, file: current, diff: diff)
            diffRevision += 1
            guard !diff.isBinary else { return }
            // Colours come a moment later: both versions are read and parsed off the main actor.
            let versions = await GitChanges.versions(of: current, in: root, on: host)
            let url = URL(filePath: current.path)
            let (old, new) = await Task.detached {
                (versions.old.map { SyntaxHighlighter.lines(of: $0, url: url) }, versions.new.map { SyntaxHighlighter.lines(of: $0, url: url) })
            }.value
            if ticket == loads, shown?.root == root, shown?.file.path == file.path, shown?.diff == diff {
                shown?.oldColours = old
                shown?.newColours = new
                diffRevision += 1
            }
        } catch {
            if ticket == loads, shown?.root == root, shown?.file.path == file.path { shown?.error = error.localizedDescription }
        }
    }
}

extension ChangedFile.Kind {
    var title: String {
        switch self {
        case .modified: String(localized: "Modified")
        case .added: String(localized: "Added")
        case .deleted: String(localized: "Deleted")
        case .renamed: String(localized: "Renamed")
        case .untracked: String(localized: "Untracked: new, not yet in git")
        case .conflicted: String(localized: "Conflict")
        }
    }

    var color: Color {
        switch self {
        case .added, .untracked: StudioColor.success
        case .deleted, .conflicted: StudioColor.failure
        case .modified, .renamed: StudioColor.accent
        }
    }
}

/// The side panel's list of changed files, by repository.
struct ChangesPanel: View {
    let changes: ProjectChanges
    /// Opens the Commit window on a repository.
    var commit: ((String) -> Void)?
    /// Each repository's branch and ahead/behind, by its root.
    var summaries: [String: GitSummary] = [:]
    /// The project's repositories, to commit the ticked files from here.
    var git: ProjectGit?
    /// Only this repository's changes, as the Git log's uncommitted row shows them; nil for all of them.
    var root: String?

    private var repositories: [ProjectChanges.Repository] {
        guard let root else { return changes.repositories }
        return changes.repositories.filter { $0.root == root }
    }

    private var count: Int { repositories.reduce(0) { $0 + $1.files.count } }
    @State private var message = ""
    @State private var amend = false
    @State private var committing = false
    @State private var commitError: String?

    private var isMultiRepository: Bool { repositories.count > 1 }
    /// Files listed per repository; a folder of untracked files can hold thousands.
    static let shownLimit = 300
    @State private var filter = ""
    @State private var showsActionError = false
    /// Repositories whose files are folded away, by root.
    @State private var folded = Set<String>()
    /// The files picked in the list — click, ⇧/⌘-click, ⌘A — for what their menu does to all of them.
    @State private var selected = Set<ChangeKey>()
    /// The picked files waiting for Roll Back to be confirmed.
    @State private var rollingBack: [ChangeKey] = []

    /// The picked files as they are now, by repository.
    private func files(_ keys: some Collection<ChangeKey>) -> [(root: String, files: [ChangedFile])] {
        repositories.compactMap { repository in
            let paths = Set(keys.filter { $0.root == repository.root }.map(\.path))
            let files = repository.files.filter { paths.contains($0.path) }
            return files.isEmpty ? nil : (repository.root, files)
        }
    }

    private func matching(_ files: [ChangedFile]) -> [ChangedFile] {
        let words = filter.lowercased().split(separator: " ")
        guard !words.isEmpty else { return files }
        return files.filter { file in words.allSatisfy { file.path.lowercased().contains($0) } }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(count == 0 ? "No changes" : "Changed files: \(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if changes.isLoading { ProgressView().controlSize(.mini) }
                if let commit, count > 0, !isMultiRepository, let root = repositories.first?.root {
                    Button { commit(root) } label: { Image(systemName: "rectangle.split.2x1") }
                        .buttonStyle(.borderless)
                        .help("The Commit window, to commit parts of files (⌥⌘K)")
                        .accessibilityLabel("Commit Window")
                }
                if let error = changes.actionError {
                    // A button: the error was a hover away only, and stayed after the commit (the user, 2026-12-14).
                    Button { showsActionError = true } label: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.waiting)
                    }
                    .buttonStyle(.borderless)
                    .help(Text(verbatim: error))
                    .accessibilityLabel("What went wrong")
                    .popover(isPresented: $showsActionError, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Staging or reverting failed").font(.headline)
                            Text(verbatim: error).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Spacer()
                                Button("Dismiss") { showsActionError = false; changes.dismissActionError() }
                                    .keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding(14)
                        .frame(width: 380)
                    }
                }
                Button {
                    changes.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Read the changes again")
                .accessibilityLabel("Refresh")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            // The filter only where there is something to look for: a short list shows whole.
            if count > 12 || !filter.isEmpty {
                TextField("Filter", text: $filter, prompt: Text("Filter files"))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            List(selection: $selected) {
                ForEach(repositories) { repository in
                    if let error = repository.error {
                        Text(verbatim: error)
                            .font(.code(-2))
                            .foregroundStyle(StudioColor.failure)
                            .lineLimit(4)
                    }
                    let files = matching(repository.files)
                    if isMultiRepository, !repository.files.isEmpty {
                        repositoryHeader(repository)
                    }
                    let isFolded = isMultiRepository && folded.contains(repository.root)
                    if !isFolded, !files.isEmpty {
                        // One list, as IntelliJ's commit tool window has it: a file's box puts it in the commit
                        // (the index), and the commit takes the ticked files.
                        Section {
                            ForEach(files.prefix(Self.shownLimit)) { file in row(file, in: repository.root) }
                            if files.count > Self.shownLimit {
                                Text("And \(files.count - Self.shownLimit) more").font(.caption).foregroundStyle(.secondary)
                            }
                        } header: {
                            let ticked = repository.files.count(where: \.isStaged)
                            HStack(spacing: 6) {
                                Toggle(isOn: Binding(get: { ticked == repository.files.count }, set: { on in
                                    if on { changes.stageAll(in: repository.root) } else { changes.unstageAll(in: repository.root) }
                                })) {
                                    Text(ticked == 0 ? String(localized: "Tick the files to commit") : String(localized: "\(ticked) of \(repository.files.count) to commit"))
                                }
                                .toggleStyle(.checkbox)
                                .help("Put every change in the commit, or none")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: ChangeKey.self) { keys in
                let picked = files(keys).flatMap(\.files)
                if !picked.isEmpty {
                    if picked.count == 1, let key = keys.first, let file = picked.first {
                        Button("Show the Diff") { changes.show(file, in: key.root) }
                    }
                    Button(picked.count == 1 ? "Put in the Commit" : "Put \(picked.count) Files in the Commit") {
                        for group in files(keys) { changes.setStaged(true, group.files, in: group.root) }
                    }
                    .disabled(picked.allSatisfy(\.isStaged))
                    Button(picked.count == 1 ? "Leave Out of the Commit" : "Leave \(picked.count) Files Out of the Commit") {
                        for group in files(keys) { changes.setStaged(false, group.files, in: group.root) }
                    }
                    .disabled(!picked.contains(where: \.isStaged))
                    Divider()
                    Button(picked.count == 1 ? "Roll Back…" : "Roll Back \(picked.count) Files…", role: .destructive) { rollingBack = Array(keys) }
                }
            } primaryAction: { keys in
                if keys.count == 1, let key = keys.first, let file = files(keys).first?.files.first { changes.show(file, in: key.root) }
            }
            // One file picked shows its diff, as a click did; several are picked for their menu.
            .onChange(of: selected) { _, keys in
                if keys.count == 1, let key = keys.first, let file = files(keys).first?.files.first { changes.show(file, in: key.root) }
            }
            .confirmationDialog(rollingBack.count == 1 ? Text("Roll back \((rollingBack[0].path as NSString).lastPathComponent)?") : Text("Roll back \(rollingBack.count) files?"),
                                isPresented: Binding(get: { !rollingBack.isEmpty }, set: { if !$0 { rollingBack = [] } })) {
                Button("Roll Back", role: .destructive) {
                    for group in files(rollingBack) { changes.revert(group.files, in: group.root) }
                    selected = []
                    rollingBack = []
                }
            } message: {
                Text("Their changes are thrown away and they go back to the last commit; new files that aren't in git yet are deleted.")
            }
            if git != nil, count > 0 || amend {
                commitBox
            }
        }
    }

    /// Repositories with files ticked for the commit.
    private var tickedRoots: [String] {
        repositories.filter { $0.files.contains(where: \.isStaged) }.map(\.root)
    }

    /// Amend works on one repository: the only one, or the only one with ticked files.
    private var amendRoot: String? {
        if repositories.count == 1 { return repositories.first?.root }
        return tickedRoots.count == 1 ? tickedRoots.first : nil
    }

    private var canCommit: Bool {
        !committing && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!tickedRoots.isEmpty || (amend && amendRoot != nil))
    }

    /// The message and the buttons under the files, as IntelliJ's commit tool window has them: the ticked files go in.
    private var commitBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(StudioColor.hairline).frame(height: 1).padding(.horizontal, -12)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $message)
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                if message.isEmpty {
                    Text("Commit message")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 52)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(StudioColor.hairline))
            if let commitError {
                Text(verbatim: commitError).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(5).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Toggle("Amend", isOn: $amend)
                    .toggleStyle(.checkbox)
                    .disabled(amendRoot == nil)
                    .help(amendRoot == nil ? LocalizedStringKey("Amend works in one repository at a time") : LocalizedStringKey("Change the last commit instead of making a new one"))
                    .onChange(of: amend) {
                        guard amend, message.isEmpty, let root = amendRoot, let repository = git?.repository(at: root) else { return }
                        Task { message = (try? await repository.lastMessage()) ?? "" }
                    }
                Spacer()
                if committing { ProgressView().controlSize(.small) }
                Button("Commit and Push") { Task { await commitTicked(thenPush: true) } }
                    .disabled(!canCommit)
                    .help("Commit, then push to the branch it tracks — a new branch to one of its own name, tracked from then on")
                Button(amend ? LocalizedStringKey("Amend") : LocalizedStringKey("Commit")) { Task { await commitTicked(thenPush: false) } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCommit)
                    .help(tickedRoots.count > 1 ? Text("\(tickedRoots.count) commits, one per repository (⌘↩)") : Text("Commit the ticked files (⌘↩)"))
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    /// Commits the ticked files of each repository that has some, with the message; then pushes, if asked, to
    /// the branch each tracks.
    private func commitTicked(thenPush: Bool) async {
        guard let git else { return }
        let targets = tickedRoots.isEmpty ? [amendRoot].compactMap { $0 } : tickedRoots
        committing = true
        commitError = nil
        var failures: [String] = []
        for root in targets {
            guard let repository = git.repository(at: root) else { continue }
            let name = (root as NSString).lastPathComponent
            let ticked = repositories.first { $0.root == root }?.files.filter(\.isStaged) ?? []
            do {
                try await repository.commit(ticked.map { CommitPart(file: $0) }, message: message, amend: amend && root == amendRoot)
            } catch {
                failures.append("\(name): \(error.localizedDescription)")
                continue
            }
            guard thenPush else { continue }
            do {
                // A new branch, tracking nothing yet, goes to the remote under its own name and tracks it from then on
                // (`push -u`): it stopped here before (the user, 2026-12-14).
                guard let target = try await repository.pushTarget() else {
                    failures.append(String(localized: "\(name): committed, not pushed — the repository has no remote"))
                    continue
                }
                try await repository.push(to: target)
            } catch {
                failures.append(String(localized: "\(name): committed, the push failed — \(error.localizedDescription)"))
            }
        }
        committing = false
        if failures.isEmpty {
            message = ""
            amend = false
            changes.dismissActionError()
        } else {
            commitError = failures.joined(separator: "\n")
        }
        await git.reload()
        changes.refresh()
    }

    /// A repository with changes, over its files: its name, branch, ahead/behind, how many files, and Commit….
    private func repositoryHeader(_ repository: ProjectChanges.Repository) -> some View {
        let summary = summaries[repository.root]
        let isFolded = folded.contains(repository.root)
        return HStack(spacing: 6) {
            Button {
                withAnimation(.snappy) {
                    if isFolded { folded.remove(repository.root) } else { folded.insert(repository.root) }
                }
            } label: {
                Image(systemName: isFolded ? "chevron.right" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 12)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isFolded ? "Show the files" : "Hide the files")
            Image(systemName: "shippingbox").foregroundStyle(StudioColor.accent)
            Text(verbatim: repository.name).fontWeight(.semibold).lineLimit(1)
            if let summary {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch").imageScale(.small)
                    Text(verbatim: summary.branch ?? String(localized: "detached HEAD")).lineLimit(1).truncationMode(.middle)
                    if summary.ahead > 0 { Text(verbatim: "↑\(summary.ahead)").foregroundStyle(StudioColor.success) }
                    if summary.behind > 0 { Text(verbatim: "↓\(summary.behind)").foregroundStyle(StudioColor.accent) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Text(verbatim: "\(repository.files.count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(StudioColor.waiting.opacity(0.2)))
                .foregroundStyle(StudioColor.waiting)
            if let commit {
                Button("Commit…") { commit(repository.root) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Commit in \(repository.name): choose the files and hunks and write the message")
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 2)
        .listRowSeparator(.hidden)
    }

    private func row(_ file: ChangedFile, in root: String) -> some View {
        ChangeRow(file: file, isShown: changes.shown?.root == root && changes.shown?.file.path == file.path,
                  toggle: { changes.toggleStaged(file, in: root) }, show: { changes.show(file, in: root) },
                  rollback: { changes.revert(file, in: root) })
            .tag(ChangeKey(root: root, path: file.path))
    }
}

/// A changed file: its box (in the commit or not), its kind, name and folder; on hover the way to roll it back,
/// which asks first. Its menu has the same and the diff.
private struct ChangeRow: View {
    let file: ChangedFile
    let isShown: Bool
    let toggle: () -> Void
    let show: () -> Void
    let rollback: () -> Void
    @State private var hovering = false
    @State private var confirms = false

    var body: some View {
        HStack(spacing: 6) {
            Toggle("", isOn: Binding(get: { file.isStaged }, set: { _ in toggle() }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(file.kind == .conflicted)
                .help(file.kind == .conflicted ? "In conflict: settle it first — Merge…, Accept Yours or Accept Theirs" : file.isStaged ? "In the commit; untick to leave it out" : "Tick to put it in the commit")
            Text(verbatim: file.letter)
                .font(.code(-2).weight(.bold))
                .foregroundStyle(file.kind.color)
                .frame(width: 12)
            // The name is the way to the diff: a click shows it — again too, with the row already picked, when the
            // list has no change of selection to tell (the user, 2026-12-14: "I can't look at a diff").
            HStack(spacing: 6) {
                FileIcon(fileName: (file.path as NSString).lastPathComponent, size: 14)
                Text(verbatim: (file.path as NSString).lastPathComponent)
                    .lineLimit(1)
                    .strikethrough(file.kind == .deleted)
                    .fontWeight(isShown ? .semibold : .regular)
                let folder = (file.path as NSString).deletingLastPathComponent
                if !folder.isEmpty {
                    Text(verbatim: folder)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            // ⌘- and ⇧-clicks pick rows for their menu: no diff is read for each (the user, 2026-12-14: lag picking files).
            .simultaneousGesture(TapGesture().onEnded {
                guard NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty else { return }
                show()
            })
            Button { confirms = true } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.borderless)
                .opacity(hovering ? 1 : 0)
                .help("Roll Back: throw away the changes to this file")
                .accessibilityLabel("Roll Back")
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        // The list picks rows — one shows its diff, several go to their menu — so the row takes no click of its own.
        .onHover { hovering = $0 }
        .help(Text(verbatim: file.oldPath.map { "\($0) → \(file.path)" } ?? file.path))
        .confirmationDialog(file.kind == .untracked ? "Delete \((file.path as NSString).lastPathComponent)?" : "Roll back \((file.path as NSString).lastPathComponent)?",
                            isPresented: $confirms) {
            Button(file.kind == .untracked ? "Delete" : "Roll Back", role: .destructive, action: rollback)
        } message: {
            Text(file.kind == .untracked ? "It isn’t in git yet: the file is deleted." : "Its changes are thrown away; it goes back to the last commit.")
        }
    }
}

/// A file's diff against HEAD: removed lines red, added green, each with its old and new numbers.
struct DiffView: View {
    let shown: ProjectChanges.Shown
    /// The file at its first changed line, for the editor chosen in Settings.
    let editorTarget: EditorTarget?
    let open: (() -> Void)?
    var changes: ProjectChanges?
    /// Sends a note about the file to the task's agent; nil without a task to send it to, or while it works.
    var sendBack: ((String) -> Void)?
    /// A file in conflict: its Merge… window. Accept would `git add` it markers and all, so it isn't offered.
    var settle: (() -> Void)?
    @State private var editorProblem: String?
    @AppStorage("DiffSideBySide") private var sideBySide = false
    @State private var confirmsRevert = false
    @State private var writesNote = false
    @State private var note = ""
    /// The change the view scrolled to last, among the diff's hunks; and the row asked for, which the lines scroll to.
    @State private var hunk = 0
    @State private var target: Int?
    /// Where the diff's text scrolls: the row a change starts at, asked for anew each jump.
    @State private var scrollRequest: DiffScroll?
    /// Side by side's two columns scroll together.
    @State private var scrollLink = DiffScrollLink()

    /// The rows the changes start at, in the layout shown.
    private var hunkRows: [Int] {
        guard let diff = shown.diff, !diff.isBinary else { return [] }
        if sideBySide { return SideBySide.rows(diff).enumerated().filter { $0.element.hunk != nil }.map(\.offset) }
        return diff.lines.enumerated().filter { $0.element.kind == .hunk }.map(\.offset)
    }

    private func jump(_ by: Int) {
        let rows = hunkRows
        guard !rows.isEmpty else { return }
        hunk = min(max(hunk + by, 0), rows.count - 1)
        target = rows[hunk]
    }

    /// From file to file and from change to change, without going back to the list.
    @ViewBuilder private var navigation: some View {
        if let changes, let position = changes.position, position.count > 1 {
            ControlGroupBox {
                Button { changes.step(-1) } label: { Image(systemName: "chevron.up") }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .help("Previous file (⌥⌘↑)")
                    .accessibilityLabel("Previous file")
                Text(verbatim: "\(position.index + 1) / \(position.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 2)
                    .help("The file among the changed ones")
                Button { changes.step(1) } label: { Image(systemName: "chevron.down") }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .help("Next file (⌥⌘↓)")
                    .accessibilityLabel("Next file")
            }
        }
        let count = hunkRows.count
        if count > 1 {
            ControlGroupBox {
                Button { jump(-1) } label: { Image(systemName: "arrow.up.to.line") }
                    .keyboardShortcut(.upArrow, modifiers: [.option])
                    .disabled(hunk == 0)
                    .help("Previous change in the file (⌥↑)")
                    .accessibilityLabel("Previous change")
                Button { jump(1) } label: { Image(systemName: "arrow.down.to.line") }
                    .keyboardShortcut(.downArrow, modifiers: [.option])
                    .disabled(hunk >= count - 1)
                    .help("Next change in the file (⌥↓)")
                    .accessibilityLabel("Next change")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: shown.file.letter)
                    .font(.code().weight(.bold))
                    .foregroundStyle(shown.file.kind.color)
                Text(verbatim: shown.file.path)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let diff = shown.diff, !diff.isBinary {
                    Text(verbatim: "+\(diff.added)").foregroundStyle(StudioColor.success)
                    Text(verbatim: "−\(diff.removed)").foregroundStyle(StudioColor.failure)
                }
                Spacer()
                navigation
                Picker("Layout", selection: $sideBySide) {
                    Image(systemName: "rectangle").tag(false).help("Unified")
                    Image(systemName: "rectangle.split.2x1").tag(true).help("Side by Side")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                if let editorProblem {
                    Text(verbatim: editorProblem)
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .lineLimit(1)
                }
                // Yours, Theirs and Mark Resolved are in the bar over the page, by each file in conflict: not twice.
                if shown.file.kind == .conflicted, let settle {
                    if let open {
                        Button(action: open) { Image(systemName: "doc.text") }
                            .buttonStyle(.borderless)
                            .help("Open the file to settle it by hand, then Mark Resolved")
                            .accessibilityLabel("Open File")
                    }
                    Button("Merge…", action: settle)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .help("Settle each conflict: Yours, Theirs or both")
                        .fixedSize()
                } else {
                diffActions
                }
            }
            .font(.callout.monospacedDigit())
            .padding(.horizontal, 16)
            .frame(height: 40)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            content
                .onChange(of: target) { _, row in
                    guard let row else { return }
                    scrollRequest = DiffScroll(line: row)
                    target = nil
                }
        }
        // Another file, or the other layout, starts from its first change.
        .onChange(of: shown.file.path) { hunk = 0 }
        .onChange(of: sideBySide) { hunk = 0 }
    }

    /// Open, the editor, Send Back, Reject and Accept: what a changed file's diff offers.
    @ViewBuilder private var diffActions: some View {
                ControlGroupBox {
                    if let open {
                        Button(action: open) { Image(systemName: "doc.text") }
                            .help("Open File")
                            .accessibilityLabel("Open File")
                    }
                    ExternalEditorButton(target: editorTarget, problem: $editorProblem)
                    if changes != nil, let sendBack {
                        Button { writesNote = true } label: { Image(systemName: "arrowshape.turn.up.left") }
                            .help("Send back: ask the task’s agent to change this file")
                            .accessibilityLabel("Send Back…")
                            .popover(isPresented: $writesNote, arrowEdge: .bottom) {
                                VStack(alignment: .trailing, spacing: 10) {
                                    TextField("What should change", text: $note, prompt: Text("What should change in this file"), axis: .vertical)
                                        .lineLimit(3...8)
                                        .frame(width: 320)
                                    Button("Send") {
                                        sendBack(note)
                                        note = ""
                                        writesNote = false
                                    }
                                    .keyboardShortcut(.defaultAction)
                                    .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                                .padding(14)
                            }
                    }
                    if changes != nil {
                        Button { confirmsRevert = true } label: { Image(systemName: "arrow.uturn.backward") }
                            .help("Reject: throw this change away")
                            .accessibilityLabel("Reject…")
                    }
                }
                if let changes {
                    Color.clear.frame(width: 0, height: 0)
                        .confirmationDialog("Throw away the changes to \((shown.file.path as NSString).lastPathComponent)?", isPresented: $confirmsRevert) {
                            Button("Reject Changes", role: .destructive) { changes.revert(shown.file, in: shown.root) }
                        } message: {
                            Text(shown.file.kind == .untracked || shown.file.kind == .added ? "The new file is deleted." : "The file goes back to the last commit.")
                        }
                    Button { changes.toggleStaged(shown.file, in: shown.root) } label: {
                        Label(shown.file.isStaged ? "Unaccept" : "Accept", systemImage: shown.file.isStaged ? "checkmark.circle.fill" : "checkmark")
                    }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(shown.file.isStaged ? .secondary : StudioColor.success)
                        .help(shown.file.isStaged ? "Take it out of the index" : "Keep it: add it to the index")
                }
    }

    @ViewBuilder private var content: some View {
        if let error = shown.error {
            Text(verbatim: error)
                .font(.code())
                .foregroundStyle(StudioColor.failure)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let diff = shown.diff {
            if diff.isBinary {
                note("A binary file; there is no text to compare.")
            } else if diff.lines.isEmpty {
                note("No differences.")
            } else {
                // One text a column, so lines are selected across and copied as code (the user, 2026-12-14).
                if sideBySide {
                    let rows = SideBySide.rows(diff)
                    HStack(spacing: 0) {
                        DiffText(lines: rows.map { row in row.hunk.map { DiffTextLine($0, runs: nil) } ?? row.left.map { DiffTextLine($0, runs: runs(for: $0, in: shown)) } ?? DiffTextLine() },
                                 numbers: .old, scroll: scrollRequest, linked: scrollLink, version: changes.map { "\($0.diffRevision)" })
                        Rectangle().fill(StudioColor.hairline).frame(width: 1)
                        DiffText(lines: rows.map { row in row.hunk.map { DiffTextLine($0, runs: nil) } ?? row.right.map { DiffTextLine($0, runs: runs(for: $0, in: shown)) } ?? DiffTextLine() },
                                 numbers: .new, scroll: scrollRequest, linked: scrollLink, version: changes.map { "\($0.diffRevision)" })
                    }
                } else {
                    DiffText(lines: diff.lines.map { DiffTextLine($0, runs: runs(for: $0, in: shown)) }, scroll: scrollRequest, version: changes.map { "\($0.diffRevision)" })
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A line's text in the theme's colours where its file was coloured, plain where not.
struct CodeText: View {
    let text: String
    let runs: [SyntaxRun]?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(attributed)
    }

    private var attributed: AttributedString {
        let shown = text.isEmpty ? " " : text
        var string = AttributedString(shown)
        let dark = scheme == .dark
        string.foregroundColor = Color(nsColor: JetBrainsTheme.color(for: nil, dark: dark))
        guard let runs, !runs.isEmpty else { return string }
        let utf16 = shown.utf16
        for run in runs where run.range.upperBound <= utf16.count {
            guard let lower = utf16.index(utf16.startIndex, offsetBy: run.range.lowerBound, limitedBy: utf16.endIndex),
                  let upper = utf16.index(utf16.startIndex, offsetBy: run.range.upperBound, limitedBy: utf16.endIndex),
                  let from = AttributedString.Index(lower, within: string), let to = AttributedString.Index(upper, within: string) else { continue }
            string[from..<to].foregroundColor = Color(nsColor: JetBrainsTheme.color(for: run.kind, dark: dark))
            if run.kind == .comment { string[from..<to].font = .code().italic() }
        }
        return string
    }
}

/// A diff line's colours: its line in the old or the new file.
private func runs(for line: DiffLine, in shown: ProjectChanges.Shown) -> [SyntaxRun]? {
    if let number = line.newNumber, let colours = shown.newColours, number - 1 < colours.count { return colours[number - 1] }
    if let number = line.oldNumber, let colours = shown.oldColours, number - 1 < colours.count { return colours[number - 1] }
    return nil
}

struct DiffRow: View {
    let line: DiffLine
    let runs: [SyntaxRun]?
    /// Long lines wrap within the pane instead of running on.
    var wraps = false
    /// The width every row of the diff takes, so a line's colour runs as a band to the right edge however short
    /// the line is: the widest line's, at least the pane's. Nil leaves the row its own width.
    var width: CGFloat?

    /// The width of the widest of these lines as rows draw them, numbers and marker included. The font is
    /// monospaced, so the line with the most characters is the widest; tabs count as four.
    static func contentWidth(of lines: [DiffLine]) -> CGFloat {
        guard let longest = lines.max(by: { $0.text.utf16.count < $1.text.utf16.count }) else { return 0 }
        let text = longest.text.replacingOccurrences(of: "\t", with: "    ") as NSString
        return ceil(text.size(withAttributes: [.font: CodeFont.ns(0)]).width) + 2 * (44 + 6) + 18 + 12
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            DiffNumber(value: line.oldNumber)
            DiffNumber(value: line.newNumber)
            Text(verbatim: line.kind.marker)
                .foregroundStyle(line.kind.tint)
                .frame(width: 18)
            if line.kind == .hunk || line.kind == .note {
                Text(verbatim: line.text).foregroundStyle(.secondary)
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: !wraps, vertical: wraps)
            } else {
                CodeText(text: line.text, runs: runs)
                    .fixedSize(horizontal: !wraps, vertical: wraps)
            }
            Spacer(minLength: 0)
        }
        .font(.code())
        .padding(.vertical, 1)
        .frame(minWidth: width, alignment: .leading)
        .background(line.kind.background)
    }
}

/// Two columns: the old file's line on the left, the new one's on the right.
private struct SideBySideRow: View {
    let row: SideBySide.Row
    let shown: ProjectChanges.Shown

    var body: some View {
        if let hunk = row.hunk {
            Text(verbatim: hunk.text)
                .font(.code())
                .foregroundStyle(.secondary)
                .padding(.leading, 56)
                .padding(.vertical, 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hunk.kind.background)
        } else {
            HStack(alignment: .top, spacing: 0) {
                half(row.left, number: row.left?.oldNumber)
                Rectangle().fill(StudioColor.hairline).frame(width: 1)
                half(row.right, number: row.right?.newNumber)
            }
            .font(.code())
        }
    }

    private func half(_ line: DiffLine?, number: Int?) -> some View {
        HStack(alignment: .top, spacing: 0) {
            DiffNumber(value: number)
            if let line {
                CodeText(text: line.text, runs: runs(for: line, in: shown))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer()
            }
        }
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(line.map { $0.kind == .context ? Color.clear : $0.kind.background } ?? Color.secondary.opacity(0.05))
    }
}

struct DiffNumber: View {
    let value: Int?

    var body: some View {
        Text(verbatim: value.map(String.init) ?? "")
            .foregroundStyle(.tertiary)
            .frame(width: 44, alignment: .trailing)
            .padding(.trailing, 6)
    }
}

extension DiffLine.Kind {
    var marker: String {
        switch self {
        case .added: "+"
        case .removed: "−"
        default: ""
        }
    }

    var tint: Color {
        switch self {
        case .added: StudioColor.success
        case .removed: StudioColor.failure
        default: .secondary
        }
    }

    var background: Color {
        switch self {
        case .added: StudioColor.success.opacity(0.13)
        case .removed: StudioColor.failure.opacity(0.13)
        case .hunk: StudioColor.accent.opacity(0.08)
        default: .clear
        }
    }
}

/// A changed file in the list, by its repository and path.
struct ChangeKey: Hashable {
    let root: String
    let path: String
}
