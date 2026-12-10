import CodeEditing
import Environments
import StudioArt
import SwiftUI

/// The Git window's Log, after JetBrains' Log: the commits with the graph of branches, the branches and tags at
/// each, and the chosen commit's message, files and what it changed in each.
struct GitLogView: View {
    let git: ProjectGit
    let search: String
    /// Asks for a branch name and creates it at the commit.
    let newBranch: (String) -> Void
    /// Opens the interactive rebase with this base.
    let rebaseInteractively: (String) -> Void
    /// The working copy's changes, shown as the log's first row.
    let changes: ProjectChanges
    /// The diff of the changed file picked there, as the code's diff page shows it.
    let localDiff: () -> AnyView?
    @State private var chosen: GitLogEntry.ID?
    /// The uncommitted changes are chosen, as a commit would be.
    @State private var showsLocal = false
    @State private var resetting: GitLogEntry?
    /// A commit opened across the whole page, at this file.
    @State private var reviewing: (entry: GitLogEntry, file: GitCommitFile?)?
    /// The chosen commit's file whose diff is shown under the log.
    @State private var chosenFile: GitCommitFile?

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    /// The rows shown; filtered rows lose the graph, which no longer joins up.
    private var shown: (entries: [GitLogEntry], graph: [GitGraphRow]?) {
        guard !query.isEmpty else { return (git.log, git.graph.count == git.log.count ? git.graph : nil) }
        let lowered = query.lowercased()
        return (git.log.filter { entry in
            entry.subject.localizedCaseInsensitiveContains(query) || entry.author.localizedCaseInsensitiveContains(query)
                || entry.hash.hasPrefix(lowered) || entry.refs.contains { $0.localizedCaseInsensitiveContains(query) }
        }, nil)
    }

    var body: some View {
        if let reviewing {
            GitCommitReview(git: git, entry: reviewing.entry, close: { self.reviewing = nil }, file: reviewing.file)
        } else {
            log
        }
    }

    private var log: some View {
        let entry = git.log.first { $0.id == chosen }
        let local = showsLocal && localCount > 0
        // The diff's share of the height and the details' of the width stay as the user left them.
        return RememberedVSplit(storageKey: "GitLogDiffShare", minTop: 180, minBottom: 120) {
            // The log's share stays as the user left it: an HSplitView divided the width anew whenever the log
            // reloaded, so picking another repository narrowed the log and cut its hashes.
            // The commit's details only once a commit is picked: until then the log has the whole width. Hidden
            // rather than left out, so the table — its scroll, its selection — stays the same view.
            RememberedSplit(storageKey: "GitLogDetailsShare", minLeading: 420, minTrailing: 280, defaultFraction: 0.3, hidesTrailing: entry == nil && !local) {
                VStack(spacing: 0) {
                    if localCount > 0, query.isEmpty { localRow }
                    table
                }
            } trailing: {
                Group {
                    if local {
                        ChangesPanel(changes: changes, commit: { git.showCommit(in: $0) }, summaries: git.summaries, git: git, root: git.root)
                            .padding(.top, 8)
                    } else if let entry {
                        CommitDetailsView(git: git, entry: entry, chosenFile: $chosenFile) { reviewing = (entry, $0) }
                    } else {
                        Text("Pick a commit to see what it changed.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } bottom: {
            if local, changes.shown?.root == git.root, let diff = localDiff() {
                diff
            } else if !local, let entry {
                CommitDiffPane(git: git, entry: entry, file: chosenFile) { reviewing = (entry, $0) }
            }
        }
        .onChange(of: chosen) {
            chosenFile = nil
            if chosen != nil { showsLocal = false }
        }
        // A changed file picked anywhere shows here, with the uncommitted changes chosen.
        .onChange(of: changes.shown?.file.path) {
            if changes.shown?.root == git.root, changes.shown != nil { choseLocal() }
        }
        // What is changed comes first: the uncommitted changes are chosen while nothing else is.
        .onAppear { if chosen == nil, localCount > 0 { showsLocal = true } }
        .onChange(of: localCount) { if chosen == nil { showsLocal = localCount > 0 } }
        .onChange(of: git.root) {
            showsLocal = chosen == nil && localCount > 0
        }
        #if DEBUG
        // `-StudioGitCommit YES` chooses the newest commit, for screenshots of the details.
        .onChange(of: git.log.first?.id) {
            if chosen == nil, UserDefaults.standard.bool(forKey: "StudioGitCommit") { chosen = git.log.first?.id }
            // `-StudioGitReview YES` opens it across the page.
            if reviewing == nil, UserDefaults.standard.bool(forKey: "StudioGitReview"), let first = git.log.first { reviewing = (first, nil) }
        }
        #endif
        .confirmationDialog(resetTitle, isPresented: Binding(get: { resetting != nil }, set: { if !$0 { resetting = nil } }), presenting: resetting) { entry in
            Button("Soft — keep the changes staged") { reset(entry, .soft) }
            Button("Mixed — keep the changes, unstaged") { reset(entry, .mixed) }
            Button("Keep — drop the commits, keep local changes") { reset(entry, .keep) }
            Button("Hard — drop the commits and local changes", role: .destructive) { reset(entry, .hard) }
        } message: { _ in
            Text("The commits after it leave the branch. Hard also throws away uncommitted changes.")
        }
    }

    /// The changed files of the repository shown.
    private var localCount: Int {
        changes.repositories.first { $0.root == git.root }?.files.count ?? 0
    }

    private func choseLocal() {
        chosen = nil
        showsLocal = true
    }

    /// The uncommitted changes as the log's first row, after Git clients: a hollow dot on the graph's line, picked
    /// as a commit is.
    private var localRow: some View {
        let isChosen = showsLocal
        let ticked = changes.repositories.first { $0.root == git.root }?.files.count(where: \.isStaged) ?? 0
        return HStack(spacing: 8) {
            Circle()
                .strokeBorder(isChosen ? Color.white : StudioColor.waiting, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                .frame(width: 11, height: 11)
                .padding(.leading, 13)
            Text("Uncommitted changes").italic().fontWeight(.medium)
            Text("\(localCount) changed").foregroundStyle(isChosen ? Color.white.opacity(0.8) : .secondary)
            if ticked > 0 {
                Text("\(ticked) ticked").font(.caption).foregroundStyle(isChosen ? Color.white.opacity(0.8) : StudioColor.success)
            }
            Spacer()
        }
        .font(.callout)
        .foregroundStyle(isChosen ? Color.white : .primary)
        .frame(height: GitLogTable.rowHeight)
        .background(isChosen ? StudioColor.accent : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { choseLocal() }
        .help("What is changed and not committed yet: the files, what to commit, and each file’s diff")
        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline).frame(height: 1) }
    }

    private var table: some View {
        let shown = shown
        return Group {
            GitLogTable(entries: shown.entries, graph: shown.graph, selection: chosen, select: { chosen = $0 }, menu: menuItems)
                .overlay {
                    if git.log.isEmpty {
                        Text(git.loadingLog ? "Loading…" : "No commits yet.").foregroundStyle(.secondary)
                    } else if shown.entries.isEmpty {
                        Text("No commits match.").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var resetTitle: String {
        String(localized: "Reset \(git.state.branch ?? "HEAD") to \(resetting?.short ?? "")?")
    }

    /// The commit's context menu, as the table shows it.
    private func menuItems(_ entry: GitLogEntry) -> [NSMenuItem] {
        let current = git.state.branch ?? "HEAD"
        var items: [NSMenuItem] = [
            ActionMenuItem(String(localized: "Copy Revision Number"), symbol: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.hash, forType: .string)
            },
            .separator(),
            ActionMenuItem(String(localized: "Checkout Revision"), symbol: "arrow.uturn.backward.circle") {
                git.perform(String(localized: "Checking out \(entry.short)…")) { try await $0.checkoutRevision(entry.hash) }
            },
            ActionMenuItem(String(localized: "New Branch…"), symbol: "arrow.triangle.branch") { newBranch(entry.hash) },
            .separator(),
            ActionMenuItem(String(localized: "Cherry-Pick onto “\(current)”"), symbol: "arrow.right.doc.on.clipboard") {
                git.perform(String(localized: "Cherry-picking \(entry.short)…")) { try await $0.cherryPick(entry) }
            },
            ActionMenuItem(String(localized: "Revert Commit"), symbol: "arrow.uturn.left") {
                git.perform(String(localized: "Reverting \(entry.short)…")) { try await $0.revert(entry) }
            },
            .separator(),
            ActionMenuItem(String(localized: "Reset “\(current)” to Here…"), symbol: "clock.arrow.circlepath") { resetting = entry },
        ]
        if !entry.parents.isEmpty {
            items.append(ActionMenuItem(String(localized: "Interactively Rebase from Here…"), symbol: "list.number") {
                guard let repository = git.repository else { return }
                Task {
                    if await repository.isAncestor(entry.hash) {
                        rebaseInteractively(entry.hash + "^")
                    } else {
                        git.error = String(localized: "\(entry.short) isn’t in \(current)’s history: only its own commits can be rebased from here.")
                    }
                }
            })
        }
        return items
    }

    private func reset(_ entry: GitLogEntry, _ mode: GitResetMode) {
        git.perform(String(localized: "Resetting to \(entry.short)…")) { try await $0.reset(to: entry.hash, mode: mode) }
    }
}

/// A branch or tag at a commit, as a badge.
private struct RefBadge: View {
    let ref: String

    var body: some View {
        let look = GitRefLook.of(ref)
        let color = Color(nsColor: look.color)
        Label { Text(verbatim: look.name) } icon: { Image(systemName: look.symbol) }
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.15)))
            .foregroundStyle(color)
            .fixedSize()
    }
}

/// A commit's message, who and when, its files, and the chosen file's diff against the first parent.
struct CommitDetailsView: View {
    let git: ProjectGit
    let entry: GitLogEntry
    /// Opens the commit across the whole page, at a file.
    /// The chosen file, kept by a page that shows its diff itself; without it the diff is under the files.
    var chosenFile: Binding<GitCommitFile?>?
    var review: ((GitCommitFile?) -> Void)?
    @State private var details: GitCommitDetails?
    @State private var ownFile: GitCommitFile?
    @State private var error: String?

    private var file: GitCommitFile? { chosenFile?.wrappedValue ?? ownFile }

    private func choose(_ changed: GitCommitFile?) {
        if let chosenFile { chosenFile.wrappedValue = changed } else { ownFile = changed }
    }

    /// The message's first line, and the rest without the blank line between.
    private var message: (subject: String, body: String) {
        let text = details?.message ?? entry.subject
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(parts.first ?? ""), parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "")
    }

    var body: some View {
        Group {
            if chosenFile != nil {
                card
            } else {
                VSplitView {
                    card.frame(minHeight: 140, idealHeight: 260)
                    CommitDiffPane(git: git, entry: entry, file: ownFile, review: review)
                        .frame(minHeight: 120, maxHeight: .infinity)
                }
            }
        }
        .task(id: entry.id) { await load() }
    }

    private var card: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if let error {
                        Label { Text(verbatim: error).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                            .font(.caption)
                            .foregroundStyle(StudioColor.failure)
                    }
                    files
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: message.subject)
                .font(.headline)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !message.body.isEmpty {
                Text(verbatim: message.body)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !entry.refs.isEmpty {
                HStack(spacing: 4) { ForEach(entry.refs, id: \.self) { RefBadge(ref: $0) } }
            }
            if !entry.author.isEmpty {
                authorLine
            }
        }
    }

    private var authorLine: some View {
            HStack(spacing: 8) {
                Avatar(name: entry.author, key: entry.email)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(verbatim: entry.author).fontWeight(.medium)
                        if !entry.email.isEmpty { Text(verbatim: entry.email).foregroundStyle(.tertiary) }
                    }
                    HStack(spacing: 6) {
                        Text(entry.date, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                        Text(verbatim: "·")
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.hash, forType: .string)
                        } label: {
                            Label { Text(verbatim: entry.short).font(.caption.monospaced()) } icon: { Image(systemName: "doc.on.doc") }
                        }
                        .buttonStyle(.borderless)
                        .help("Copy Revision Number")
                        if entry.isMerge { Text("merge of \(entry.parents.count)") }
                    }
                    .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            .padding(.top, 2)
    }

    @ViewBuilder private var files: some View {
        if let details {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.isMerge ? "\(details.files.count) files changed against the first parent" : "\(details.files.count) files changed")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(details.files) { fileRow($0) }
                }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
            }
        } else if error == nil {
            ProgressView().controlSize(.small)
        }
    }

    private func fileRow(_ changed: GitCommitFile) -> some View {
        let name = (changed.path as NSString).lastPathComponent
        let folder = (changed.path as NSString).deletingLastPathComponent
        return HStack(spacing: 6) {
            FileIcon(fileName: name)
            Text(verbatim: name).lineLimit(1)
            Text(verbatim: changed.oldPath.map { "← \($0)" } ?? folder)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 4)
            Text(verbatim: changed.letter)
                .font(.caption.monospaced().weight(.bold))
                .foregroundStyle(changed.kind.color)
        }
        .font(.callout)
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 5).fill(file == changed ? StudioColor.accent.opacity(0.2) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { review?(changed) }
        .onTapGesture { choose(changed) }
        .help(Text(verbatim: changed.oldPath.map { "\($0) → \(changed.path)" } ?? changed.path))
    }

    private func load() async {
        details = nil
        error = nil
        guard let repository = git.repository else { return }
        do {
            let loaded = try await repository.details(of: entry)
            details = loaded
            if file == nil || !loaded.files.contains(where: { $0 == file }) { choose(loaded.files.first) }
        } catch is CancellationError {
            // Read again elsewhere — another repository, Git left: nothing went wrong.
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

/// A commit's file's diff, coloured by its language, with a button that opens the commit across the page.
struct CommitDiffPane: View {
    let git: ProjectGit
    let entry: GitLogEntry
    let file: GitCommitFile?
    var review: ((GitCommitFile?) -> Void)?
    @State private var diff: FileDiff?
    @State private var colours: [Int: [SyntaxRun]] = [:]
    @State private var error: String?
    private let wrapping = DiffWrapping()

    private var wraps: Bool { wrapping.wraps(file?.path) }

    private struct Key: Equatable {
        let entry: GitLogEntry.ID
        let file: GitCommitFile?
    }

    var body: some View {
        diffPane
            .task(id: Key(entry: entry.id, file: file)) { await loadDiff() }
    }

    @ViewBuilder private var diffPane: some View {
        VStack(spacing: 0) {
            if let file {
                HStack(spacing: 8) {
                    FileIcon(fileName: (file.path as NSString).lastPathComponent)
                    Text(verbatim: file.path).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let diff, !diff.isBinary {
                        Text(verbatim: "+\(diff.added)").foregroundStyle(StudioColor.success)
                        Text(verbatim: "−\(diff.removed)").foregroundStyle(StudioColor.failure)
                    }
                    DiffWrapToggle(wrapping: wrapping, path: file.path)
                    if let review {
                        Button { review(file) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                            .buttonStyle(.borderless)
                            .keyboardShortcut("d", modifiers: .command)
                            .help("Open the commit's changes across the page (⌘D, or double-click a file)")
                            .accessibilityLabel("Open the commit's changes")
                    }
                }
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 12)
                .frame(height: 30)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            Group {
                if let diff {
                    if diff.isBinary {
                        Text("A binary file.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        DiffLines(diff: diff, colours: colours, wraps: wraps)
                    }
                } else {
                    Text(error ?? (file == nil ? String(localized: "Pick a file to see its diff.") : String(localized: "Loading…")))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func loadDiff() async {
        diff = nil
        colours = [:]
        error = nil
        guard let file, let repository = git.repository else { return }
        do {
            let loaded = try await repository.diff(of: file, in: entry)
            guard !Task.isCancelled else { return }
            diff = loaded
            colours = GitCommitReview.colours(of: loaded, path: file.path)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// A diff's lines: long ones wrapped, or scrolled to sideways with the scroller always shown.
struct DiffLines: View {
    let diff: FileDiff
    let colours: [Int: [SyntaxRun]]
    let wraps: Bool

    var body: some View {
        if wraps {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(diff.lines.enumerated()), id: \.offset) { index, line in
                        DiffRow(line: line, runs: colours[index], wraps: true)
                    }
                }
                .padding(.vertical, 6)
            }
        } else {
            GeometryReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.lines.enumerated()), id: \.offset) { index, line in
                            DiffRow(line: line, runs: colours[index])
                        }
                    }
                    .padding(.vertical, 6)
                    // Every row as wide as the pane at least, so a line's colour runs to its edge.
                    .frame(minWidth: proxy.size.width, alignment: .leading)
                }
                .scrollIndicators(.visible)
            }
        }
    }
}

/// Whether long lines wrap: on for prose (Markdown, text) and off for code unless turned on, remembered for each.
struct DiffWrapping: DynamicProperty {
    @AppStorage("DiffWrapsProse") var prose = true
    @AppStorage("DiffWrapsCode") var code = false

    static func isProse(_ path: String?) -> Bool {
        ["md", "markdown", "txt", "rst", "adoc", "org", ""].contains(((path ?? "") as NSString).pathExtension.lowercased())
    }

    func wraps(_ path: String?) -> Bool { Self.isProse(path) ? prose : code }

    func toggle(_ path: String?) {
        if Self.isProse(path) { prose = !prose } else { code = !code }
    }
}

/// The button over a diff that wraps its long lines or lets them run.
struct DiffWrapToggle: View {
    let wrapping: DiffWrapping
    let path: String

    var body: some View {
        let wraps = wrapping.wraps(path)
        Button { wrapping.toggle(path) } label: { Image(systemName: "text.word.spacing") }
            .buttonStyle(.borderless)
            .foregroundStyle(wraps ? StudioColor.accent : .secondary)
            .help(wraps ? "Long lines wrap. Click to scroll them sideways instead." : "Long lines run on. Click to wrap them.")
            .accessibilityLabel(wraps ? "Don't wrap long lines" : "Wrap long lines")
    }
}

/// A person's initials in a circle of a colour of their own.
private struct Avatar: View {
    let name: String
    let key: String

    var body: some View {
        let initials = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        let index = (key.isEmpty ? name : key).unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        let color = Color(nsColor: GitPalette.color(index))
        Text(verbatim: initials.isEmpty ? "?" : initials)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(Circle().fill(color.gradient))
    }
}

extension GitCommitFile {
    var letter: String {
        switch kind {
        case .modified: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .untracked: "U"
        case .conflicted: "!"
        }
    }
}
