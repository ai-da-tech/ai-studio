import Environments
import StudioArt
import SwiftUI

/// The Git tab's Log, after JetBrains' Log: the commits with the graph of branches, the branches and tags at
/// each, and the chosen commit's message, files and what it changed in each.
struct GitLogView: View {
    let git: ProjectGit
    let search: String
    /// Asks for a branch name and creates it at the commit.
    let newBranch: (String) -> Void
    /// Opens the interactive rebase with this base.
    let rebaseInteractively: (String) -> Void
    @State private var chosen: GitLogEntry.ID?
    @State private var resetting: GitLogEntry?

    private static let rowHeight: CGFloat = 24
    private static let laneWidth: CGFloat = 14

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    /// The rows shown with their graph; filtered rows lose the graph, which no longer joins up.
    private var rows: [(entry: GitLogEntry, graph: GitGraphRow?)] {
        guard !query.isEmpty else { return Array(zip(git.log, git.graph.map(Optional.some))) }
        return git.log.filter { entry in
            entry.subject.localizedCaseInsensitiveContains(query) || entry.author.localizedCaseInsensitiveContains(query)
                || entry.hash.hasPrefix(query.lowercased()) || entry.refs.contains { $0.localizedCaseInsensitiveContains(query) }
        }
        .map { ($0, nil) }
    }

    private var graphWidth: CGFloat {
        guard query.isEmpty else { return 0 }
        let lanes = min(git.graph.map(\.width).max() ?? 1, 16)
        return CGFloat(lanes) * Self.laneWidth + 6
    }

    var body: some View {
        HSplitView {
            list
                .frame(minWidth: 380, idealWidth: 640, maxWidth: .infinity)
            Group {
                if let entry = git.log.first(where: { $0.id == chosen }) {
                    CommitDetailsView(git: git, entry: entry)
                } else {
                    Text("Pick a commit to see what it changed.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 280, idealWidth: 420, maxWidth: .infinity)
        }
        #if DEBUG
        // `-StudioGitCommit YES` chooses the newest commit, for screenshots of the details.
        .onChange(of: git.log.first?.id) {
            if chosen == nil, UserDefaults.standard.bool(forKey: "StudioGitCommit") { chosen = git.log.first?.id }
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

    private var resetTitle: String {
        String(localized: "Reset \(git.state.branch ?? "HEAD") to \(resetting?.short ?? "")?")
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows, id: \.entry.id) { row in
                    line(row.entry, graph: row.graph)
                }
            }
        }
        .overlay {
            if git.log.isEmpty {
                Text("No commits yet.").foregroundStyle(.secondary)
            } else if rows.isEmpty {
                Text("No commits match.").foregroundStyle(.secondary)
            }
        }
    }

    private func line(_ entry: GitLogEntry, graph: GitGraphRow?) -> some View {
        let isChosen = chosen == entry.id
        return HStack(spacing: 8) {
            if let graph {
                GraphCell(row: graph, isHead: entry.refs.contains { $0.hasPrefix("HEAD") }, isMerge: entry.isMerge, laneWidth: Self.laneWidth)
                    .frame(width: graphWidth, height: Self.rowHeight)
            }
            ForEach(entry.refs, id: \.self) { RefBadge(ref: $0) }
            Text(verbatim: entry.subject)
                .lineLimit(1)
                .foregroundStyle(entry.isMerge ? .secondary : .primary)
            Spacer(minLength: 8)
            Text(verbatim: entry.author).foregroundStyle(.secondary).lineLimit(1).frame(width: 120, alignment: .leading)
            Text(entry.date, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                .foregroundStyle(.secondary).monospacedDigit().lineLimit(1).frame(width: 130, alignment: .leading)
            Text(verbatim: entry.short).font(.caption.monospaced()).foregroundStyle(.tertiary).frame(width: 64, alignment: .leading)
        }
        .font(.callout)
        .padding(.leading, graph == nil ? 10 : 2)
        .padding(.trailing, 10)
        .frame(height: Self.rowHeight)
        .background(isChosen ? StudioColor.accent.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { chosen = entry.id }
        .contextMenu { menu(for: entry) }
    }

    @ViewBuilder private func menu(for entry: GitLogEntry) -> some View {
        let current = git.state.branch ?? "HEAD"
        Button("Copy Revision Number") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.hash, forType: .string)
        }
        Divider()
        Button("Checkout Revision") {
            git.perform(String(localized: "Checking out \(entry.short)…")) { try await $0.checkoutRevision(entry.hash) }
        }
        Button("New Branch…") { newBranch(entry.hash) }
        Divider()
        Button("Cherry-Pick onto “\(current)”") {
            git.perform(String(localized: "Cherry-picking \(entry.short)…")) { try await $0.cherryPick(entry) }
        }
        Button("Revert Commit") {
            git.perform(String(localized: "Reverting \(entry.short)…")) { try await $0.revert(entry) }
        }
        Divider()
        Button("Reset “\(current)” to Here…") { resetting = entry }
        Button("Interactively Rebase from Here…") {
            guard let repository = git.repository else { return }
            Task {
                if await repository.isAncestor(entry.hash) {
                    rebaseInteractively(entry.hash + "^")
                } else {
                    git.error = String(localized: "\(entry.short) isn’t in \(current)’s history: only its own commits can be rebased from here.")
                }
            }
        }
        .disabled(entry.parents.isEmpty)
    }

    private func reset(_ entry: GitLogEntry, _ mode: GitResetMode) {
        git.perform(String(localized: "Resetting to \(entry.short)…")) { try await $0.reset(to: entry.hash, mode: mode) }
    }
}

/// The graph for one row: lines from the row above and to the row below, and the commit's dot.
private struct GraphCell: View {
    let row: GitGraphRow
    let isHead: Bool
    let isMerge: Bool
    let laneWidth: CGFloat

    static let palette: [Color] = [StudioColor.accent, .orange, StudioColor.success, .purple, .pink, .teal, .yellow, .red, .indigo, .brown]

    var body: some View {
        Canvas { context, size in
            func x(_ lane: Int) -> CGFloat { CGFloat(lane) * laneWidth + laneWidth / 2 + 4 }
            let middle = size.height / 2
            for line in row.lines {
                let (top, bottom) = line.half == .top ? (CGFloat(0), middle) : (middle, size.height)
                var path = Path()
                path.move(to: CGPoint(x: x(line.from), y: top))
                if line.from == line.to {
                    path.addLine(to: CGPoint(x: x(line.to), y: bottom))
                } else {
                    let bend = (bottom - top) * 0.6
                    path.addCurve(to: CGPoint(x: x(line.to), y: bottom),
                                  control1: CGPoint(x: x(line.from), y: top + bend),
                                  control2: CGPoint(x: x(line.to), y: bottom - bend))
                }
                context.stroke(path, with: .color(Self.palette[line.color % Self.palette.count]), lineWidth: 1.6)
            }
            let color = Self.palette[row.color % Self.palette.count]
            let radius: CGFloat = isHead ? 5 : 3.5
            let dot = Path(ellipseIn: CGRect(x: x(row.column) - radius, y: middle - radius, width: radius * 2, height: radius * 2))
            if isMerge {
                context.fill(dot, with: .color(StudioColor.pane))
                context.stroke(dot, with: .color(color), lineWidth: 1.6)
            } else {
                context.fill(dot, with: .color(color))
                if isHead { context.stroke(dot, with: .color(StudioColor.pane), lineWidth: 1.5) }
            }
        }
    }
}

/// A branch or tag at a commit, as git decorates it: `HEAD -> main`, `origin/main`, `tag: v1.0`.
private struct RefBadge: View {
    let ref: String

    var body: some View {
        let (name, symbol, color) = look
        Label { Text(verbatim: name) } icon: { Image(systemName: symbol) }
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.15)))
            .foregroundStyle(color)
            .fixedSize()
    }

    private var look: (String, String, Color) {
        if ref.hasPrefix("HEAD -> ") { return (String(ref.dropFirst("HEAD -> ".count)), "checkmark.circle.fill", StudioColor.accent) }
        if ref == "HEAD" { return ("HEAD", "smallcircle.filled.circle", StudioColor.accent) }
        if ref.hasPrefix("tag: ") { return (String(ref.dropFirst("tag: ".count)), "tag", .orange) }
        if ref.contains("/") { return (ref, "cloud", .purple) }
        return (ref, "arrow.triangle.branch", StudioColor.success)
    }
}

/// A commit's message, who and when, its files, and the chosen file's diff against the first parent.
struct CommitDetailsView: View {
    let git: ProjectGit
    let entry: GitLogEntry
    @State private var details: GitCommitDetails?
    @State private var file: GitCommitFile?
    @State private var diff: FileDiff?
    @State private var error: String?

    /// The message's first line, and the rest without the blank line between.
    private var message: (subject: String, body: String) {
        let text = details?.message ?? entry.subject
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(parts.first ?? ""), parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "")
    }

    var body: some View {
        VSplitView {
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
            .frame(minHeight: 140, idealHeight: 260)
            diffPane
                .frame(minHeight: 120, maxHeight: .infinity)
        }
        .task(id: entry.id) { await load() }
        .task(id: file) { await loadDiff() }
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
        .onTapGesture { file = changed }
        .help(Text(verbatim: changed.oldPath.map { "\($0) → \(changed.path)" } ?? changed.path))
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
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, line in
                                    DiffRow(line: line, runs: nil)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                } else {
                    Text(file == nil ? "Pick a file to see its diff." : "Loading…")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func load() async {
        details = nil
        file = nil
        diff = nil
        error = nil
        guard let repository = git.repository else { return }
        do {
            let loaded = try await repository.details(of: entry)
            details = loaded
            file = loaded.files.first
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadDiff() async {
        diff = nil
        guard let file, let repository = git.repository else { return }
        do { diff = try await repository.diff(of: file, in: entry) } catch { self.error = error.localizedDescription }
    }
}

/// A person's initials in a circle of a colour of their own.
private struct Avatar: View {
    let name: String
    let key: String

    var body: some View {
        let initials = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        let index = (key.isEmpty ? name : key).unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        let color = GraphCell.palette[index % GraphCell.palette.count]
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
