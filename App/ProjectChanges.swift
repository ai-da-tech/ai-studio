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

        /// The file's path on the project's host, as agents' tools take it.
        var fullPath: String {
            (root as NSString).appendingPathComponent(file.path)
        }
    }

    private(set) var repositories: [Repository] = []
    private(set) var isLoading = false
    private(set) var shown: Shown?
    private var host: (any ProjectHost)?

    var count: Int { repositories.reduce(0) { $0 + $1.files.count } }

    /// Where to read from, once the repositories' folders on the host are known.
    func configure(host: any ProjectHost, roots: [String]) {
        self.host = host
        if repositories.map(\.root) != roots { repositories = roots.map { Repository(root: $0) } }
        refresh()
    }

    func refresh() {
        guard let host, !isLoading, !repositories.isEmpty else { return }
        isLoading = true
        Task {
            for index in repositories.indices {
                do {
                    repositories[index].files = try await GitChanges.files(in: repositories[index].root, on: host)
                    repositories[index].error = nil
                } catch {
                    repositories[index].files = []
                    repositories[index].error = error.localizedDescription
                }
            }
            isLoading = false
            if let shown { await load(shown.file, in: shown.root) }
        }
    }

    func show(_ file: ChangedFile, in root: String) {
        shown = Shown(root: root, file: file)
        Task { await load(file, in: root) }
    }

    func closeDiff() {
        shown = nil
    }

    /// What went wrong with the last stage, unstage or revert.
    private(set) var actionError: String?

    /// Accepts the shown change into the index, or takes it back out.
    func toggleStaged(_ file: ChangedFile, in root: String) {
        perform(root) { host in
            if file.isStaged { try await GitChanges.unstage(file, in: root, on: host) } else { try await GitChanges.stage(file, in: root, on: host) }
        }
    }

    /// Throws the change away, and the diff with it.
    func revert(_ file: ChangedFile, in root: String) {
        if shown?.file.path == file.path { shown = nil }
        perform(root) { host in try await GitChanges.revert(file, in: root, on: host) }
    }

    private func perform(_ root: String, _ action: @escaping (any ProjectHost) async throws -> Void) {
        guard let host else { return }
        Task {
            do {
                try await action(host)
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
            refresh()
        }
    }

    private func load(_ file: ChangedFile, in root: String) async {
        guard let host else { return }
        // The file may have been committed or reverted since.
        let current = repositories.first { $0.root == root }?.files.first { $0.path == file.path } ?? file
        do {
            let diff = try await GitChanges.diff(of: current, in: root, on: host)
            if shown?.root == root, shown?.file.path == file.path { shown = Shown(root: root, file: current, diff: diff) }
        } catch {
            if shown?.root == root, shown?.file.path == file.path { shown?.error = error.localizedDescription }
        }
    }
}

extension ChangedFile.Kind {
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
    /// Files listed per repository; a folder of untracked files can hold thousands.
    static let shownLimit = 300

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(changes.count == 0 ? "No changes" : "Changed files: \(changes.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if changes.isLoading { ProgressView().controlSize(.mini) }
                if let error = changes.actionError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioColor.waiting)
                        .help(Text(verbatim: error))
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
            List {
                ForEach(changes.repositories) { repository in
                    Section {
                        if let error = repository.error {
                            Text(verbatim: error)
                                .font(.caption.monospaced())
                                .foregroundStyle(StudioColor.failure)
                                .lineLimit(4)
                        }
                        ForEach(repository.files.prefix(Self.shownLimit)) { file in
                            row(file, in: repository.root)
                        }
                        if repository.files.count > Self.shownLimit {
                            Text("And \(repository.files.count - Self.shownLimit) more")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        if changes.repositories.count > 1 { Text(verbatim: repository.name) }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
    }

    private func row(_ file: ChangedFile, in root: String) -> some View {
        let isShown = changes.shown?.root == root && changes.shown?.file.path == file.path
        return HStack(spacing: 8) {
            Text(verbatim: file.letter)
                .font(.caption.monospaced().weight(.bold))
                .foregroundStyle(file.kind.color)
                .frame(width: 12)
            Text(verbatim: (file.path as NSString).lastPathComponent)
                .lineLimit(1)
                .strikethrough(file.kind == .deleted)
            if file.isStaged {
                Image(systemName: "checkmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(StudioColor.success)
                    .help("Accepted: in the index")
            }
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
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .listRowBackground(isShown ? StudioColor.accent.opacity(0.15) : Color.clear)
        .onTapGesture { changes.show(file, in: root) }
        .help(Text(verbatim: file.oldPath.map { "\($0) → \(file.path)" } ?? file.path))
    }
}

/// A file's diff against HEAD: removed lines red, added green, each with its old and new numbers.
struct DiffView: View {
    let shown: ProjectChanges.Shown
    /// ai-editor at the first changed line.
    let editorLink: URL?
    let open: (() -> Void)?
    var changes: ProjectChanges?
    /// Sends a note about the file to the task's agent; nil without a task to send it to, or while it works.
    var sendBack: ((String) -> Void)?
    @State private var editorProblem: String?
    @State private var confirmsRevert = false
    @State private var writesNote = false
    @State private var note = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: shown.file.letter)
                    .font(.callout.monospaced().weight(.bold))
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
                if let editorProblem {
                    Text(verbatim: editorProblem)
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .lineLimit(1)
                }
                if let open {
                    Button("Open File", action: open)
                        .controlSize(.small)
                }
                if let editorLink {
                    Button("Open in ai-editor") { editorProblem = ExternalEditor.open(editorLink) }
                        .controlSize(.small)
                }
                if let changes {
                    Divider().frame(height: 16)
                    if let sendBack {
                        Button("Send Back…") { writesNote = true }
                            .controlSize(.small)
                            .help("Ask the task’s agent to change this file")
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
                    Button("Reject…") { confirmsRevert = true }
                        .controlSize(.small)
                        .help("Throw this change away")
                        .confirmationDialog("Throw away the changes to \((shown.file.path as NSString).lastPathComponent)?", isPresented: $confirmsRevert) {
                            Button("Reject Changes", role: .destructive) { changes.revert(shown.file, in: shown.root) }
                        } message: {
                            Text(shown.file.kind == .untracked || shown.file.kind == .added ? "The new file is deleted." : "The file goes back to the last commit.")
                        }
                    Button(shown.file.isStaged ? "Unaccept" : "Accept") { changes.toggleStaged(shown.file, in: shown.root) }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(shown.file.isStaged ? .secondary : StudioColor.success)
                        .help(shown.file.isStaged ? "Take it out of the index" : "Keep it: add it to the index")
                }
            }
            .font(.callout.monospacedDigit())
            .padding(.horizontal, 16)
            .frame(height: 40)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            content
        }
    }

    @ViewBuilder private var content: some View {
        if let error = shown.error {
            Text(verbatim: error)
                .font(.callout.monospaced())
                .foregroundStyle(StudioColor.failure)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let diff = shown.diff {
            if diff.isBinary {
                note("A binary file; there is no text to compare.")
            } else if diff.lines.isEmpty {
                note("No differences.")
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, line in
                            DiffRow(line: line)
                        }
                    }
                    .padding(.vertical, 6)
                    .textSelection(.enabled)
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

private struct DiffRow: View {
    let line: DiffLine

    var body: some View {
        HStack(spacing: 0) {
            number(line.oldNumber)
            number(line.newNumber)
            Text(verbatim: marker)
                .foregroundStyle(tint)
                .frame(width: 18)
            Text(verbatim: line.text.isEmpty ? " " : line.text)
                .foregroundStyle(line.kind == .hunk || line.kind == .note ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
        }
        .font(.system(.callout, design: .monospaced))
        .padding(.vertical, 1)
        .background(background)
    }

    private var marker: String {
        switch line.kind {
        case .added: "+"
        case .removed: "−"
        default: ""
        }
    }

    private var tint: Color {
        switch line.kind {
        case .added: StudioColor.success
        case .removed: StudioColor.failure
        default: .secondary
        }
    }

    private var background: Color {
        switch line.kind {
        case .added: StudioColor.success.opacity(0.13)
        case .removed: StudioColor.failure.opacity(0.13)
        case .hunk: StudioColor.accent.opacity(0.08)
        default: .clear
        }
    }

    private func number(_ value: Int?) -> some View {
        Text(verbatim: value.map(String.init) ?? "")
            .foregroundStyle(.tertiary)
            .frame(width: 44, alignment: .trailing)
            .padding(.trailing, 6)
    }
}
