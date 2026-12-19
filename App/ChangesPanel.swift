import CodeEditing
import Environments
import Observation
import StudioArt
import SwiftUI
import SourceControl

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

/// Kept by the workspace when Git moves between a tab, a dock and the navigator.
@MainActor @Observable
final class GitDraft {
    var messages: [String: String] = [:]
    var amending: [String: String] = [:]
    var committing = false
    var errors: [String: String] = [:]
}

/// The side panel's list of changed files, by repository.
struct ChangesPanel: View {
    let changes: ProjectChanges
    let openFile: (URL) -> Void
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
    let draft: GitDraft
    private var draftKey: String { root ?? (repositories.count == 1 ? repositories[0].root : "") }
    private var message: String {
        get { draft.messages[draftKey] ?? "" }
        nonmutating set { draft.messages[draftKey] = newValue }
    }
    private var amend: Bool {
        get { draft.amending[draftKey].map { $0 == amendRoot } ?? false }
        nonmutating set {
            draft.amending[draftKey] = newValue ? amendRoot : nil
        }
    }
    private var committing: Bool { draft.committing }
    private var commitError: String? {
        get { draft.errors[draftKey] }
        nonmutating set { draft.errors[draftKey] = newValue }
    }

    private var isMultiRepository: Bool { repositories.count > 1 }
    /// Files listed per repository; a folder of untracked files can hold thousands.
    private func revealCurrentPage() {
        guard let shown = changes.shown,
              let repo = changes.repositories.first(where: { $0.root == shown.root }),
              repo.files.count > Self.shownLimit,
              let index = changes.matching(repo.files).firstIndex(where: { $0.path == shown.file.path }),
              index >= (limits[repo.root] ?? Self.shownLimit) else { return }
        limits[repo.root] = (index / Self.shownLimit + 1) * Self.shownLimit
    }

    static let shownLimit = 300
    private var filter: String {
        get { changes.fileFilter }
        nonmutating set { limits.removeAll(); changes.fileFilter = newValue }
    }
    @State private var limits: [String: Int] = [:]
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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter files", text: Binding(get: { filter }, set: { filter = $0 }))
                        .textFieldStyle(.plain)
                    if !filter.isEmpty {
                        Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Clear")
                    }
                }
                .font(.callout)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                if changes.isLoading { ProgressView().controlSize(.mini) }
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
                                    .buttonStyle(.glass)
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
            List(selection: $selected) {
                ForEach(repositories) { repository in
                    if let error = repository.error {
                        Text(verbatim: error)
                            .font(.code(-2))
                            .foregroundStyle(StudioColor.failure)
                            .lineLimit(4)
                    }
                    let matches = changes.matching(repository.files)
                    let files = matches.prefix(limits[repository.root] ?? Self.shownLimit)
                    if files.isEmpty, !filter.isEmpty, !isMultiRepository, repository.error == nil {
                        Text("Nothing found").foregroundStyle(.secondary)
                    }
                    if isMultiRepository, !repository.files.isEmpty {
                        repositoryHeader(repository)
                    }
                    let isFolded = isMultiRepository && folded.contains(repository.root)
                    if !isFolded, !files.isEmpty {
                        // One list, as IntelliJ's commit tool window has it: a file's box puts it in the commit
                        // (the index), and the commit takes the ticked files.
                        Section {
                            ForEach(files) { file in row(file, in: repository.root) }
                            if matches.count > files.count {
                                Button("Show more (\(matches.count - files.count))") {
                                    limits[repository.root] = files.count + Self.shownLimit
                                }.buttonStyle(.link)
                            }
                        } header: {
                            let eligible = files.filter { $0.kind != .conflicted }
                            let ticked = eligible.count(where: \.isStaged)
                            HStack(spacing: 6) {
                                Toggle(isOn: Binding(get: { !eligible.isEmpty && ticked == eligible.count }, set: { on in
                                    changes.setStaged(on, Array(eligible), in: repository.root)
                                })) {
                                    Text(ticked == 0 ? String(localized: "Tick the files to commit") : String(localized: "\(ticked) of \(eligible.count) to commit"))
                                }
                                .toggleStyle(.checkbox)
                                .disabled(eligible.isEmpty)
                                .help("Select or deselect the listed files")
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
                        if file.kind != .deleted {
                            Button("Open File") { openFile(URL(filePath: key.root).appending(path: file.path)) }
                        }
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
                guard keys.count == 1, let key = keys.first, let file = files(keys).first?.files.first else { return }
                if file.kind == .deleted { changes.show(file, in: key.root) }
                else { openFile(URL(filePath: key.root).appending(path: file.path)) }
            }
            .onChange(of: amendRoot) {
                if !amend { draft.amending[draftKey] = nil }
            }
            // A bulk action must never act on an old selection hidden by a new filter or repository.
            .onChange(of: filter) { selected.removeAll() }
            .onChange(of: changes.shown.map { $0.root + "\u{0}" + $0.file.path }) {
                revealCurrentPage()
            }
            .onChange(of: root) {
                selected.removeAll()
                limits.removeAll()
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
            if !filter.isEmpty || count > Self.shownLimit {
                let staged = repositories.reduce(0) { $0 + $1.files.count(where: \.isStaged) }
                let visible = repositories.reduce(0) { $0 + changes.matching($1.files).prefix(limits[$1.root] ?? Self.shownLimit).count(where: \.isStaged) }
                if staged > visible {
                    Button {
                        changes.fileFilter = ""
                        for repo in repositories { limits[repo.root] = repo.files.count }
                    } label: {
                        Label("\(staged - visible) staged files outside the list", systemImage: "eye.slash")
                            .font(.caption)
                    }
                    .buttonStyle(.link)
                }
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: Binding(get: { message }, set: { message = $0 }))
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
                Toggle("Amend", isOn: Binding(get: { amend }, set: { amend = $0 }))
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .disabled(committing || amendRoot == nil)
                    .help(amendRoot == nil ? LocalizedStringKey("Amend works in one repository at a time") : LocalizedStringKey("Change the last commit instead of making a new one"))
                    .onChange(of: amend) {
                        guard amend, message.isEmpty, let root = amendRoot, let repository = git?.repository(at: root) else { return }
                        Task {
                            let last = try? await repository.lastMessage()
                            guard amend, amendRoot == root, message.isEmpty else { return }
                            message = last ?? ""
                        }
                    }
                Spacer(minLength: 0)
                if committing { ProgressView().controlSize(.small) }
                Button { Task { await commitTicked(thenPush: true) } } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("Commit and Push").fixedSize()
                        Image(systemName: "arrow.up.circle").accessibilityLabel("Commit and Push")
                    }
                }
                .disabled(!canCommit)
                .help("Commit, then push to the branch it tracks — a new branch to one of its own name, tracked from then on")
                Button(amend ? LocalizedStringKey("Amend") : LocalizedStringKey("Commit")) { Task { await commitTicked(thenPush: false) } }
                    .fixedSize()
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glassProminent)
                    .disabled(!canCommit)
                    .help(tickedRoots.count > 1 ? Text("\(tickedRoots.count) commits, one per repository (⌘↩)") : Text("Commit the ticked files, the ones Accepted in the diff (⌘↩)"))
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    /// Commits the ticked files of each repository that has some, with the message; then pushes, if asked, to
    /// the branch each tracks.
    private func commitTicked(thenPush: Bool) async {
        guard let git, canCommit else { return }
        let key = draftKey
        let snapshot = repositories
        let originalMessage = message
        let amendTarget = amend ? amendRoot : nil
        let targets = tickedRoots.isEmpty ? [amendRoot].compactMap { $0 } : tickedRoots
        draft.committing = true
        commitError = nil
        var failures: [String] = []
        var committed = 0
        for root in targets {
            let name = (root as NSString).lastPathComponent
            // Out of reach is said, not passed over as if it went in.
            guard let repository = git.repository(at: root) else {
                failures.append(String(localized: "\(name): not committed — the repository can’t be reached"))
                continue
            }
            let ticked = snapshot.first { $0.root == root }?.files.filter(\.isStaged) ?? []
            do {
                try await repository.commit(ticked.map { CommitPart(file: $0) }, message: originalMessage, amend: root == amendTarget)
                committed += 1
            } catch let error as GitRepository.IndexNotSynced {
                // Committed: the commit stands and the push goes on; it isn't made again.
                committed += 1
                failures.append("\(name): \(error.localizedDescription)")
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
        draft.committing = false
        if committed > 0 { draft.amending[key] = nil }
        if failures.isEmpty {
            if draft.messages[key] == originalMessage { draft.messages[key] = nil }
            changes.dismissActionError()
        } else {
            draft.errors[key] = failures.joined(separator: "\n")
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
                    .buttonStyle(.glass)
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
                    .truncationMode(.middle)
                    .layoutPriority(1)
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

/// A changed file in the list, by its repository and path.
struct ChangeKey: Hashable {
    let root: String
    let path: String
}
