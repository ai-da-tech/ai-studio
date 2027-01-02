import AppKit
import CodeEditing
import LanguageServers
import Environments
import Observation
import Running
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// The project's files as a tree, read lazily: a folder's contents load when it is opened. A project with
/// several repositories shows each at the top with its branch and changes — open from the start when there are a
/// few, closed when there are many — and a switch to show one of them alone.
struct FileTree: View {
    let files: OpenFiles
    let roots: [URL]
    /// Where the files are: this Mac, an SSH host or a sandbox.
    let host: any ProjectHost
    let isLocal: Bool
    let selection: URL?
    let openFromTree: (URL) -> Void
    @Binding var trashTarget: URL?
    let trashed: LocalTrashTarget?
    @State private var fileError: String?
    /// The one repository shown alone; nil for all. The page keeps it: Run and Debug offer that repository's.
    @Binding var focused: URL?
    /// Each repository's branch and ahead/behind, by its path.
    var summaries: [String: GitSummary] = [:]
    /// How many files each repository has changed, by its path.
    var changes: [String: Int] = [:]
    /// What git says of each file and folder: the name in its colour, a letter or a dot at the end; ignored ones dimmed.
    var decorations = GitDecorations()
    /// A changed file's way to its diff, nil for one with no change: a "Show the Diff" in its menu and on its letter.
    var diffAction: (URL) -> (() -> Void)? = { _ in nil }
    /// Opens the Git page on a repository.
    var showInGit: ((String) -> Void)?
    /// Adds a folder to the project, as its settings do; nil where the project's files aren't on this Mac.
    var addFolder: (() -> Void)?
    /// Opens the project's settings, where a git repository is added.
    var editProject: (() -> Void)?
    /// Takes a repository out of the project, its files left where they are.
    var removeRoot: ((URL) -> Void)?
    @State private var removing: URL?
    /// The row the list has selected, by click or arrow keys; a file there is opened.
    @State private var highlight: URL?
    @State private var expanded: Set<URL> = []
    @State private var missingRoots: Set<URL> = []
    @State private var children: [URL: [FileEntry]] = [:]
    /// The file whose git history is shown.
    @State private var history: URL?
    @State private var annotated: URL?
    /// What the filter at the bottom keeps: files and folders whose names hold it, in the folders read so far.
    @State private var filter = ""
    /// The row to scroll to once its folders are open.
    @State private var scrollTarget: URL?

    /// Folders that are tools' output rather than the project's own files.
    static let skipped: Set<String> = [".git", ".DS_Store", "node_modules", ".build", "DerivedData", ".swiftpm", "build", "dist", "target", ".gradle", ".idea", "Pods", "__pycache__", ".venv"]

    private var visibleRoots: [URL] { roots.filter { !missingRoots.contains($0) } }
    private var isMultiRoot: Bool { roots.count > 1 }

    static func key(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    var body: some View {
        VStack(spacing: 0) {
            if isMultiRoot { repositoryBar }
            list
            if removeRoot != nil || addFolder != nil || editProject != nil {
                // The list's foot as on every page — add and remove a repository — with the filter beside them.
                ListFoot(remove: removeRoot != nil && isMultiRoot ? chosenRoot.map { root in { removing = root } } : nil,
                         removeHelp: isMultiRoot ? "Remove the chosen repository from the project" : "The project's only repository is removed in its settings") {
                    ListFootAdd(help: "Add a Repository to the Project") {
                        if let addFolder {
                            Button("Add Folder…", systemImage: "folder.badge.plus", action: addFolder)
                        }
                        if let editProject {
                            Button("Add Git Repository…", systemImage: "plus", action: editProject)
                        }
                    }
                } trailing: {
                    filterRow.padding(.leading, 6)
                }
            } else {
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                filterRow
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
            }
        }
    }

    /// At the navigator's foot, as Xcode has it.
    private var chosenRoot: URL? {
        highlight.flatMap { roots.contains($0) ? $0 : nil }
    }

    private var selectedEntry: FileEntry? {
        rows.first { $0.entry.url == highlight }?.entry
    }

    private var selectedFile: URL? {
        guard isLocal, let entry = selectedEntry, !entry.isFolder else { return nil }
        return entry.url
    }

    private func destination(_ entry: FileEntry?) -> URL? {
        if let entry { return entry.isFolder ? entry.url : entry.url.deletingLastPathComponent() }
        return focused ?? (roots.count == 1 ? roots.first : nil)
    }

    private func copyToClipboard(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
    }

    private func paste(into folder: URL) {
        let items = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let items, items.count == 1, let url = items.first, !url.hasDirectoryPath else {
            fileError = String(localized: "Copy a single file to paste it here.")
            return
        }
        copyFile(url, into: folder)
    }

    private func copyFile(_ source: URL, into folder: URL) {
        Task {
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try LocalFileCopy.copy(source, into: folder)
                }.value
                expanded.insert(folder)
                load(folder)
            } catch { fileError = error.localizedDescription }
        }
    }

    @ViewBuilder private func fileActions(_ entry: FileEntry?) -> some View {
        if let entry {
            let url = entry.url
            if isLocal, !entry.isFolder {
                Button("Copy", systemImage: "doc.on.doc") {
                    copyToClipboard(url)
                }
                Button("Duplicate", systemImage: "plus.square.on.square") {
                    copyFile(url, into: url.deletingLastPathComponent())
                }
            }
            Button("Copy Path", systemImage: "link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(Self.key(url), forType: .string)
            }
        }
        if isLocal, let folder = destination(entry) {
            Button("Paste", systemImage: "doc.on.clipboard") {
                paste(into: folder)
            }
        }
        if isLocal, let entry {
            Divider()
            Button("Move to Trash…", systemImage: "trash", role: .destructive) { trashTarget = entry.url }
        }
    }

    private var filterRow: some View {
        HStack(spacing: 5) {
            Menu { fileActions(selectedEntry) } label: {
                Label("File Actions", systemImage: "ellipsis.circle")
            }
            .labelStyle(.iconOnly).menuIndicator(.hidden).menuStyle(.borderlessButton)
            .fixedSize().help("File Actions")
            .disabled(selectedEntry == nil && (!isLocal || destination(nil) == nil))
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(filter.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
            TextField("Filter", text: $filter, prompt: Text("Filter"))
                .textFieldStyle(.plain)
                .accessibilityLabel("Filter")
            if !filter.isEmpty {
                Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Clear")
            }
        }
        .font(.callout)
        .help("Filters the folders opened so far; ⇧⌘O finds any file")
    }

    /// Which repositories show — all, or one alone — and closing them all.
    private var repositoryBar: some View {
        HStack(spacing: 6) {
            Menu {
                Button {
                    focused = nil
                } label: {
                    checked(String(localized: "All Repositories (\(visibleRoots.count))"), focused == nil)
                }
                Divider()
                ForEach(visibleRoots, id: \.self) { root in
                    Button {
                        focus(root)
                    } label: {
                        let summary = summaries[Self.key(root)]
                        let count = changes[Self.key(root)] ?? 0
                        checked(root.lastPathComponent + (summary?.branch.map { "  ·  \($0)" } ?? "") + (count > 0 ? "  ·  \(count)" : ""),
                                focused == root)
                    }
                }
            } label: {
                Label {
                    Text(verbatim: focused?.lastPathComponent ?? String(localized: "All Repositories (\(visibleRoots.count))"))
                } icon: {
                    Image(systemName: "square.stack.3d.up")
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Show every repository, or one alone")
            Spacer()
            if focused != nil {
                Button { focused = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .help("Show All Repositories")
                    .accessibilityLabel("Show All Repositories")
            }
            Button {
                expanded = []
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
            }
            .help("Collapse All")
            .accessibilityLabel("Collapse All")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 28)
        .studioGlassBar()
    }

    @ViewBuilder private func checked(_ title: String, _ isChecked: Bool) -> some View {
        if isChecked { Label(title, systemImage: "checkmark") } else { Text(verbatim: title) }
    }

    private func focus(_ root: URL) {
        focused = root
        if !expanded.contains(root) { toggle(root) }
    }

    /// VS Code's mark at a row's end: the change's letter for a file, a dot for a folder holding changes.
    @ViewBuilder private func gitMark(_ kind: ChangedFile.Kind, isFolder: Bool, showDiff: (() -> Void)? = nil) -> some View {
        if let showDiff, !isFolder {
            // The letter is the way to the file's diff, as it is in the Git page's list.
            Button(action: showDiff) {
                Text(verbatim: kind.letter)
                    .font(.code(-2).weight(.semibold))
                    .foregroundStyle(kind.color)
                    .padding(.horizontal, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: "\(kind.title) — \(String(localized: "Show the Diff"))"))
            .accessibilityLabel("Show the Diff")
            .accessibilityValue(Text(verbatim: kind.title))
        } else if isFolder {
            Circle().fill(kind.color).frame(width: 6, height: 6)
                .padding(.trailing, 3)
                .help("Holds changes")
        } else {
            Text(verbatim: kind.letter)
                .font(.code(-2).weight(.semibold))
                .foregroundStyle(kind.color)
                .padding(.trailing, 2)
                .help(kind.title)
        }
    }

    /// A repository at the top: its name, branch, ahead/behind and how many files it changed.
    private func repositoryRow(_ root: URL) -> some View {
        let summary = summaries[Self.key(root)]
        let count = changes[Self.key(root)] ?? 0
        return HStack(spacing: 6) {
            Image(systemName: "shippingbox").foregroundStyle(StudioColor.accent).frame(width: 16)
            Text(verbatim: root.lastPathComponent).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: root.path(percentEncoded: false)))
            if let summary {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch").imageScale(.small)
                    Text(verbatim: summary.branch ?? String(localized: "detached HEAD")).lineLimit(1).truncationMode(.middle)
                    if summary.ahead > 0 { Text(verbatim: "↑\(summary.ahead)").foregroundStyle(StudioColor.success) }
                    if summary.behind > 0 { Text(verbatim: "↓\(summary.behind)").foregroundStyle(StudioColor.accent) }
                }
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .help(Text(verbatim: [summary.branch ?? String(localized: "detached HEAD"), summary.ahead > 0 ? "↑\(summary.ahead)" : nil, summary.behind > 0 ? "↓\(summary.behind)" : nil].compactMap { $0 }.joined(separator: "  ")))
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 4)
            if count > 0 {
                Text(verbatim: "\(count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(StudioColor.waiting.opacity(0.2)))
                    .foregroundStyle(StudioColor.waiting)
                    .help("\(count) changed files")
            }
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            treeList
                .onChange(of: scrollTarget) { _, url in
                    guard let url else { return }
                    // No anchor: only as far as it takes to show the row, as VS Code's explorer does.
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(url) }
                    scrollTarget = nil
                }
        }
    }

    private var treeList: some View {
        List(selection: $highlight) {
            ForEach(rows, id: \.entry.url) { row in
                HStack(spacing: 4) {
                    if row.entry.isFolder {
                        Image(systemName: expanded.contains(row.entry.url) ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 12)
                    } else {
                        Color.clear.frame(width: 12)
                    }
                    if isMultiRoot, row.depth == 0 {
                        repositoryRow(row.entry.url)
                    } else {
                        let kind = decorations.kind(of: Self.key(row.entry.url), isFolder: row.entry.isFolder)
                        FileIcon(fileName: row.entry.url.lastPathComponent, isFolder: row.entry.isFolder, size: NavigatorLabelStyle.iconBox)
                        Text(verbatim: row.entry.url.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: row.entry.url.lastPathComponent))
                            .foregroundStyle(kind.map { AnyShapeStyle($0.color) }
                                             ?? (decorations.isIgnored(Self.key(row.entry.url)) ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary)))
                        if !row.entry.isFolder, files.isDirty(row.entry.url) {
                            Circle().fill(StudioColor.accent).frame(width: 7, height: 7)
                                .help("Not saved").accessibilityLabel("Not saved")
                        }
                        if let kind {
                            Spacer(minLength: 4)
                            gitMark(kind, isFolder: row.entry.isFolder, showDiff: row.entry.isFolder ? nil : diffAction(row.entry.url))
                        }
                    }
                }
                .padding(.leading, CGFloat(row.depth) * 14)
                // The list's usual size in its small rows (`DenseRows`).
                .font(.body)
                .contentShape(Rectangle())
                // Beside the list's own selection, which keeps it focused for the arrow keys: a click opens or
                // closes a folder.
                .simultaneousGesture(TapGesture().onEnded { if row.entry.isFolder { toggle(row.entry.url) } })
                .tag(row.entry.url)
            }
        }
        .contextMenu(forSelectionType: URL.self) { urls in
            if let url = urls.first, let entry = rows.first(where: { $0.entry.url == url })?.entry {
                if isMultiRoot, roots.contains(url) {
                    if let showInGit {
                        Button("Show in Git", systemImage: "arrow.triangle.branch") { showInGit(Self.key(url)) }
                    }
                    if focused == url {
                        Button("Show All Repositories", systemImage: "square.stack.3d.up") { focused = nil }
                    } else {
                        Button("Show Only This Repository", systemImage: "scope") { focus(url) }
                    }
                    if removeRoot != nil {
                        Button("Remove from Project…", systemImage: "minus.circle") { removing = url }
                    }
                    Divider()
                }
                if !entry.isFolder {
                    if let showDiff = diffAction(url) {
                        Button("Show the Diff", systemImage: "plusminus") { showDiff() }
                    }
                    Button("History…", systemImage: "clock.arrow.circlepath") { history = url }
                    Button("Annotate…", systemImage: "person.text.rectangle") { annotated = url }
                }
                if isLocal {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                Divider()
                fileActions(entry)
            } else if isLocal, destination(nil) != nil {
                fileActions(nil)
            }
        } primaryAction: { urls in
            // Return or a double click: a folder opens or closes.
            if let url = urls.first {
                if isFolder(url) { toggle(url) } else { files.keep(url) }
            }
        }
        .onKeyPress(keys: [.rightArrow]) { press in
            guard press.modifiers.intersection([.option, .command]).isEmpty, let url = highlight, isFolder(url), !expanded.contains(url) else { return .ignored }
            toggle(url)
            return .handled
        }
        .onKeyPress(keys: [.leftArrow]) { press in
            guard press.modifiers.intersection([.option, .command]).isEmpty, let url = highlight else { return .ignored }
            if isFolder(url), expanded.contains(url) {
                toggle(url)
            } else if let parent = rows.first(where: { $0.entry.url.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path })?.entry.url {
                // On a file or a closed folder: up to the folder it is in.
                highlight = parent
            } else {
                return .ignored
            }
            return .handled
        }
        // ⌥→ / ⌥← open or close the chosen folder with every folder in it; ⌥⌘→ / ⌥⌘← the whole tree.
        .treeKeys(all: { open in
            if open { openAll(isMultiRoot ? roots : roots.flatMap { (children[$0] ?? []).filter(\.isFolder).map(\.url) }) } else { expanded = [] }
        }, selected: { open in
            guard let url = highlight, isFolder(url) else { return false }
            if open {
                openAll([url])
            } else {
                let path = url.standardizedFileURL.path + "/"
                expanded = expanded.filter { $0 != url && !$0.standardizedFileURL.path.hasPrefix(path) }
            }
            return true
        })
        .navigatorFocusTarget { keyCode in
            guard isLocal else { return false }
            switch keyCode {
            case 8: // ⌘C
                guard let selectedFile else { return false }
                copyToClipboard(selectedFile)
            case 9: // ⌘V
                guard let folder = destination(selectedEntry) else { return false }
                paste(into: folder)
            case 51: // ⌘Delete
                guard let selectedFile else { return false }
                trashTarget = selectedFile
            default: return false
            }
            return true
        }
        .onCopyCommand {
            guard let url = selectedFile else { return [] }
            return [NSItemProvider(object: url as NSURL)]
        }
        .onPasteCommand(of: [.fileURL]) { _ in
            if isLocal, let folder = destination(selectedEntry) {
                paste(into: folder)
            }
        }
        .onDeleteCommand(perform: selectedFile.map { url in { trashTarget = url } })
        .onChange(of: trashed?.id) {
            guard let trashed else { return }
            if let highlight, trashed.includes(highlight) { self.highlight = nil }
            missingRoots.formUnion(roots.filter(trashed.includes))
            expanded = expanded.filter { !trashed.includes($0) }
            children = children.filter { !trashed.includes($0.key) }
            let parent = trashed.url.deletingLastPathComponent()
            if let folder = children.keys.first(where: { Self.key($0) == Self.key(parent) }) { load(folder) }
        }
        .alert("File Actions", isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("OK") { fileError = nil }
        } message: { Text(verbatim: fileError ?? "") }
        .onChange(of: highlight) { _, url in
            if let url, !isFolder(url), url != selection {
                openFromTree(url)
            }
        }
        .onChange(of: selection, initial: true) { _, url in
            if let url, url != highlight { highlight = url }
            if let url { reveal(url) }
        }
        .listStyle(.sidebar)
        // As close as the other navigators' rows (the user, 2026-12-17).
        .modifier(DenseRows())
        .scrollContentBackground(.hidden)
        .confirmationDialog(Text("Remove \(removing?.lastPathComponent ?? "") from the project?"),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove from Project", role: .destructive) {
                if let url = removing {
                    if focused == url { focused = nil }
                    removeRoot?(url)
                }
                removing = nil
            }
        } message: {
            Text("Its files stay where they are; agents and the project's pages no longer see them.")
        }
        .sheet(isPresented: Binding(get: { history != nil }, set: { if !$0 { history = nil } })) {
            if let history {
                FileHistorySheet(file: history.path(percentEncoded: false), host: host) { self.history = nil }
            }
        }
        .sheet(isPresented: Binding(get: { annotated != nil }, set: { if !$0 { annotated = nil } })) {
            if let annotated {
                AnnotateSheet(file: annotated.path(percentEncoded: false), host: host) { self.annotated = nil }
            }
        }
        .task(id: roots) {
            // A few repositories open from the start; many start closed, so each is a line to choose from.
            expanded = roots.count > 1 && roots.count <= 3 ? Set(roots) : []
            if let focused, !roots.contains(focused) { self.focused = nil }
            children = [:]
            missingRoots = []
            for root in roots { load(root) }
            #if DEBUG
            // `-StudioSheet fileHistory|annotate` opens README.md's history or annotations, for screenshots.
            if let root = roots.first, DebugSheet.wants("fileHistory") { history = root.appending(path: "README.md") }
            if let root = roots.first, DebugSheet.wants("annotate") { annotated = root.appending(path: "README.md") }
            #endif
            if isLocal { await watchFolders() }
        }
    }

    private func watchFolders() async {
        var previous = [URL: FileSynchronization.Stamp]()
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard NSApp.isActive else { continue }
            let folders = Set(children.keys).union(roots)
            let current = await FileSynchronization.Stamp.folders(Array(folders))
            guard !Task.isCancelled else { return }
            let missing = folders.subtracting(current.keys)
            let absentRoots = missing.intersection(roots)
            if missingRoots != absentRoots { missingRoots = absentRoots }
            if let focused, absentRoots.contains(focused) { self.focused = nil }
            if let highlight, missing.contains(highlight) { self.highlight = nil }
            for folder in missing where children[folder] != nil || expanded.contains(folder) {
                children[folder] = nil
                expanded.remove(folder)
            }
            for (folder, stamp) in current where previous[folder] != stamp {
                let entries = await read(folder)
                guard !Task.isCancelled else { return }
                if let highlight, highlight.deletingLastPathComponent().pathComponents == folder.pathComponents,
                   !entries.contains(where: { $0.url == highlight }) { self.highlight = nil }
                if children[folder] != entries { children[folder] = entries }
            }
            previous = current
        }
    }

    private struct Row {
        let entry: FileEntry
        let depth: Int
    }

    /// The visible rows: the root's entries and, under each open folder, its own.
    private var rows: [Row] {
        var result: [Row] = []
        let wanted = filter.trimmingCharacters(in: .whitespaces).lowercased()
        // Keep a folder when its name or any loaded descendant matches. Visit each entry once.
        func add(_ folder: URL, depth: Int) {
            for entry in children[folder] ?? [] {
                if !wanted.isEmpty {
                    let position = result.count
                    result.append(Row(entry: entry, depth: depth))
                    if entry.isFolder { add(entry.url, depth: depth + 1) }
                    if result.count == position + 1, !entry.url.lastPathComponent.lowercased().contains(wanted) {
                        result.removeLast()
                    }
                    continue
                }
                result.append(Row(entry: entry, depth: depth))
                if entry.isFolder, expanded.contains(entry.url) { add(entry.url, depth: depth + 1) }
            }
        }
        if roots.count == 1, let root = roots.first {
            add(root, depth: 0)
        } else {
            for root in visibleRoots where focused == nil || focused == root {
                result.append(Row(entry: FileEntry(url: root, isFolder: true), depth: 0))
                if !wanted.isEmpty || expanded.contains(root) { add(root, depth: 1) }
            }
        }
        return result
    }

    private func isFolder(_ url: URL) -> Bool {
        rows.first { $0.entry.url == url }?.entry.isFolder ?? false
    }

    private func toggle(_ folder: URL) {
        if expanded.contains(folder) {
            expanded.remove(folder)
        } else {
            expanded.insert(folder)
            if children[folder] == nil { load(folder) }
        }
    }

    /// Reads a folder through the host; its entries come back folders first, folder names ending in `/`.
    private func load(_ folder: URL) {
        Task { children[folder] = await read(folder) }
    }

    /// Opens the folders down to the file shown in the editor, reading those not read yet, and scrolls to its row.
    private func reveal(_ url: URL) {
        let path = url.path(percentEncoded: false)
        guard let root = roots.first(where: { path.hasPrefix(Self.key($0) + "/") }) else { return }
        let parts = path.dropFirst(Self.key(root).count + 1).split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(where: Self.skipped.contains) else { return }
        // The folders as the tree builds their URLs, so they match its rows.
        var folders: [URL] = isMultiRoot ? [root] : []
        var folder = root
        for part in parts.dropLast() {
            folder = folder.appending(path: part, directoryHint: .isDirectory)
            folders.append(folder)
        }
        if let focused, focused != root { self.focused = nil }
        Task {
            for folder in folders {
                if children[folder] == nil { children[folder] = await read(folder) }
                expanded.insert(folder)
            }
            if !filter.isEmpty, !url.lastPathComponent.lowercased().contains(filter.trimmingCharacters(in: .whitespaces).lowercased()) { return }
            scrollTarget = url
        }
    }

    private func read(_ folder: URL) async -> [FileEntry] {
        let names = (try? await host.list(folder.path(percentEncoded: false))) ?? []
        return names.compactMap { name in
            let isFolder = name.hasSuffix("/")
            let plain = isFolder ? String(name.dropLast()) : name
            guard !Self.skipped.contains(plain) else { return nil }
            return FileEntry(url: folder.appending(path: plain, directoryHint: isFolder ? .isDirectory : .notDirectory), isFolder: isFolder)
        }
    }

    /// Opens `folders` and every folder inside them, reading those not read yet — 400 folders at most, so a huge
    /// tree doesn't run away.
    private func openAll(_ folders: [URL]) {
        Task {
            var queue = folders
            var opened = 0
            while !queue.isEmpty, opened < 400 {
                let folder = queue.removeFirst()
                if children[folder] == nil { children[folder] = await read(folder) }
                expanded.insert(folder)
                opened += 1
                queue += (children[folder] ?? []).filter(\.isFolder).map(\.url)
            }
        }
    }
}

struct FileEntry: Hashable {
    let url: URL
    let isFolder: Bool
}

/// The files open as tabs on a project's page, with what each holds; a text file's edits live here until saved,
/// so switching tabs keeps them.
@MainActor
@Observable
final class OpenFiles {
    enum Content {
        case text(FileBuffer)
        case image(NSImage)
        case binary(size: Int)
        case unreadable(String)
    }

    private(set) var urls: [URL] = []
    let session = EditorSession()
    var preview: URL?
    var pinned: Set<URL> = []
    var closed: [URL] = []
    func keep(_ url: URL) {
        if preview == url { preview = nil }
    }

    func togglePin(_ url: URL) {
        keep(url)
        if pinned.remove(url) == nil { pinned.insert(url) }
    }

    func ordered(_ tabs: [URL]) -> [URL] {
        tabs.filter(pinned.contains) + tabs.filter { !pinned.contains($0) }
    }
    private(set) var contents: [URL: Content] = [:]
    /// Where the files are read from and saved to; set to the project's host when its page opens.
    var host: any ProjectHost = LocalHost()
    var changed: (URL, String) -> Void = { _, _ in }
    /// Told of each file saved, such as for Flutter's hot reload.
    var saved: (URL, String) -> Void = { _, _ in }
    /// The text to save in place of the editor's, as a formatter makes it; nil keeps it.
    var beforeSave: (URL, String) async -> String? = { _, _ in nil }

    func open(_ url: URL) {
        closed.removeAll { $0 == url }
        if !urls.contains(url) { urls.append(url) }
        guard contents[url] == nil else { return }
        let host = host
        let changed: (URL, String) -> Void = { [weak self] url, text in
            self?.keep(url)
            self?.changed(url, text)
        }
        let saved: (URL, String) -> Void = { [weak self] in self?.saved($0, $1) }
        let beforeSave: (URL, String) async -> String? = { [weak self] url, text in await self?.beforeSave(url, text) }
        Task {
            let read = await Self.read(url, from: host)
            guard urls.contains(url), contents[url] == nil else { return }
            contents[url] = switch read {
            case .text(let text): .text(FileBuffer(url: url, text: text, host: host, didSave: saved, didChange: changed, beforeSave: beforeSave))
            case .image(let data): NSImage(data: data).map { .image($0) } ?? .unreadable(String(localized: "The image can’t be read."))
            case .binary(let size): .binary(size: size)
            case .unreadable(let message): .unreadable(message)
            }
        }
    }

    func close(_ url: URL) {
        if preview != url {
            closed.removeAll { $0 == url }
            closed.insert(url, at: 0)
            closed = Array(closed.prefix(40))
        }
        keep(url)
        pinned.remove(url)
        buffer(url)?.stopAutoSave()
        urls.removeAll { $0 == url }
        contents[url] = nil
    }

    func closeAll() {
        pinned.removeAll()
        preview = nil
        closed.removeAll()
        for url in urls { buffer(url)?.stopAutoSave() }
        urls = []
        contents = [:]
    }

    func saveAll() async {
        for url in urls {
            guard let buffer = buffer(url), buffer.isDirty else { continue }
            await buffer.save()
        }
    }

    /// Each project's open files, the same in each of its windows: an edit in the Code window is the Tasks window's
    /// too, and no two windows hold the same file apart.
    private static var byProject: [UUID: OpenFiles] = [:]

    /// `project`'s open files.
    static func of(_ project: UUID) -> OpenFiles {
        watchFocus()
        if let files = byProject[project] { return files }
        let files = OpenFiles()
        byProject[project] = files
        return files
    }

    /// With Settings → Editor → Save files "On leaving the window", every changed file of every project is saved when
    /// a window or the app stops being the one in use.
    private static var watchesFocus = false

    private static func watchFocus() {
        guard !watchesFocus else { return }
        watchesFocus = true
        for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard UserDefaults.standard.string(forKey: EditorSettings.Key.autoSave) == "focus" else { return }
                    for files in byProject.values {
                        for case .text(let buffer) in files.contents.values where buffer.isDirty {
                            Task { await buffer.saveOnFocusLoss() }
                        }
                    }
                }
            }
        }
    }

    func buffer(_ url: URL) -> FileBuffer? {
        if case .text(let buffer)? = contents[url] { buffer } else { nil }
    }

    func isDirty(_ url: URL) -> Bool {
        buffer(url)?.isDirty ?? false
    }

    private enum Read: Sendable {
        case text(String)
        case image(Data)
        case binary(size: Int)
        case unreadable(String)
    }

    private nonisolated static func read(_ url: URL, from host: any ProjectHost) async -> Read {
        do {
            let data = try await host.read(url.path(percentEncoded: false))
            if ["png", "jpg", "jpeg", "gif", "heic", "webp", "icns", "tiff", "bmp"].contains(url.pathExtension.lowercased()) {
                return .image(data)
            }
            if data.prefix(8000).contains(0) { return .binary(size: data.count) }
            guard data.count <= 8_000_000 else { return .unreadable(String(localized: "The file is too large to open here (\(data.count.formatted(.byteCount(style: .file))))."))}
            return .text(String(decoding: data, as: UTF8.self))
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}

/// A text file being edited: what is on disk and what is in the editor.
@MainActor
@Observable
final class FileBuffer {
    let history = EditorHistory()
    static func hasPendingEdits(in target: LocalTrashTarget) -> Bool {
        openBuffers.allObjects.contains { buffer in
            buffer.host is LocalHost && (buffer.isDirty || buffer.savingFile) && target.includes(buffer.url)
        }
    }

    private static let openBuffers = NSHashTable<FileBuffer>.weakObjects()
    static func updateAutoSave() {
        for buffer in openBuffers.allObjects { buffer.scheduleAutoSave() }
    }
    let url: URL
    var text: String {
        didSet {
            guard !FileSynchronization.sameBytes(text, oldValue) else { return }
            updateDirtyState()
            revision &+= 1
            didChange(url, text)
            snapshot(text, delay: true)
            scheduleAutoSave()
        }
    }

    private(set) var revision = 0
    private(set) var entries: [EntryPoint] = []
    @ObservationIgnored private var scannedRevision: Int?

    /// One scan serves both the run bar and the gutter, including when a buffer is reopened.
    func updateEntries() async {
        let version = revision
        guard scannedRevision != version else { return }
        if version != 0 {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        }
        guard !Task.isCancelled, version == revision else { return }
        let scan = Task.detached(priority: .utility) { [fileName = url.lastPathComponent, text] in
            EntryPoints.find(fileName: fileName, text: text)
        }
        let found = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard !Task.isCancelled, version == revision else { return }
        scannedRevision = version
        if entries != found { entries = found }
    }
    private(set) var savedText: String {
        didSet { updateDirtyState() }
    }
    var supportsHistory: Bool { host is LocalHost && text.utf8.count <= 1_000_000 }
    private var snapshotTask: Task<Void, Never>?
    private func snapshot(_ value: String, delay: Bool = false) {
        guard host is LocalHost, UserDefaults.standard.bool(forKey: LocalHistory.preference) else { return }
        if delay { snapshotTask?.cancel() }
        let task = Task { [url] in
            if delay {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
            guard !Task.isCancelled, UserDefaults.standard.bool(forKey: LocalHistory.preference) else { return }
            try? await LocalHistory.shared.record(url, text: value)
        }
        if delay { snapshotTask = task }
    }

    func clearLocalHistory() async throws {
        snapshotTask?.cancel()
        try await LocalHistory.shared.clear(url)
    }

    func restoreVersion(_ value: String) {
        guard !savingFile else { return }
        snapshotTask?.cancel()
        snapshot(text)
        diskRevision &+= 1
        text = value
    }
    private let autoSave = EditorAutoSave()
    @ObservationIgnored private var closed = false
    @ObservationIgnored var confirmingClose = false {
        didSet { scheduleAutoSave() }
    }
    private(set) var errorMessage: String?
    private let host: any ProjectHost
    private let didSave: (URL, String) -> Void
    private let didChange: (URL, String) -> Void
    private let beforeSave: (URL, String) async -> String?

    init(url: URL, text: String, host: any ProjectHost, didSave: @escaping (URL, String) -> Void = { _, _ in }, didChange: @escaping (URL, String) -> Void = { _, _ in }, beforeSave: @escaping (URL, String) async -> String? = { _, _ in nil }) {
        self.url = url
        self.text = text
        self.savedText = text
        self.host = host
        self.didSave = didSave
        self.didChange = didChange
        self.beforeSave = beforeSave
        Self.openBuffers.add(self)
        snapshot(text)
    }

    // A scroll can redraw every tab without changing the document.
    private(set) var isDirty = false
    private func updateDirtyState() {
        let changed = !FileSynchronization.sameBytes(text, savedText)
        if changed != isDirty { isDirty = changed }
    }

    enum ExternalChange: Equatable {
        case conflict(String), missing, unreadable(String)
    }
    private(set) var externalChange: ExternalChange?
    // CodeEdit takes its initial text when the native controller is created.
    private(set) var diskRevision = 0
    private(set) var savingFile = false
    @ObservationIgnored private var readGeneration = 0

    func watchDisk() async {
        let local = host is LocalHost
        var stamp = local ? await FileSynchronization.Stamp.read(url) : nil
        await refresh()
        guard local else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            let next = await FileSynchronization.Stamp.read(url)
            guard !savingFile, next != stamp else { continue }
            stamp = next
            await refresh()
        }
    }

    private func reconcile(_ data: Data) {
        switch FileSynchronization.compare(saved: savedText, edited: text, disk: data, limit: max(8_000_000, savedText.utf8.count)) {
        case .unchanged: externalChange = nil
        case .synchronized:
            savedText = text
            externalChange = nil
        case .reload:
            replaceFromDisk(String(decoding: data, as: UTF8.self))
        case .conflict:
            externalChange = .conflict(String(decoding: data, as: UTF8.self))
        case .unsupported:
            externalChange = .unreadable(String(localized: "The changed file can’t be loaded as text."))
        }
    }

    private func readFailure(_ error: Error) {
        if host is LocalHost, (error as? CocoaError)?.code == .fileReadNoSuchFile {
            externalChange = .missing
        } else {
            externalChange = .unreadable(error.localizedDescription)
        }
    }

    func refresh() async {
        guard !savingFile else { return }
        readGeneration &+= 1
        let generation = readGeneration
        do {
            let data = try await host.read(url.path(percentEncoded: false))
            guard !Task.isCancelled, generation == readGeneration else { return }
            reconcile(data)
        } catch {
            guard !Task.isCancelled, generation == readGeneration else { return }
            readFailure(error)
        }
    }

    func reloadExternal() {
        guard case .conflict(let other) = externalChange, !savingFile else { return }
        replaceFromDisk(other)
    }

    private func replaceFromDisk(_ other: String) {
        snapshotTask?.cancel()
        snapshot(text)
        readGeneration &+= 1
        diskRevision &+= 1
        savedText = other
        text = other
        externalChange = nil
        errorMessage = nil
    }

    func stopAutoSave() {
        closed = true
        autoSave.cancel()
        Self.openBuffers.remove(self)
    }

    func saveOnFocusLoss() async {
        guard isDirty, !confirmingClose else { return }
        await save(formatting: false, automaticMode: "focus")
    }

    private func scheduleAutoSave() {
        let delay = EditorAutoSave.delay()
        autoSave.schedule(after: !closed && !confirmingClose && isDirty && externalChange == nil ? delay : nil) { [weak self] in
            guard let self, self.isDirty, EditorAutoSave.delay() == delay else { return }
            await self.save(formatting: false, automaticMode: "delay")
        }
    }

    /// Writes the editor's text through the project's host; returns whether it was saved.
    @discardableResult
    func save(formatting: Bool = true, resolving: ExternalChange? = nil, automaticMode: String? = nil) async -> Bool {
        guard !closed, !savingFile, resolving == externalChange else { return false }
        savingFile = true
        let started = revision
        defer {
            savingFile = false
            if revision != started && isDirty { scheduleAutoSave() }
        }
        readGeneration &+= 1
        autoSave.cancel()
        // Formatted first when Settings → Editor says so; the editor shows what was saved.
        let original = text
        if formatting, let formatted = await beforeSave(url, original), revision == started, formatted != text {
            text = formatted
            diskRevision &+= 1
        }
        let prepared = revision
        do {
            let data = try await host.read(url.path(percentEncoded: false))
            if case .conflict(let expected) = resolving, data.elementsEqual(expected.utf8) {
                // Overwrite only the version the user acknowledged.
            } else {
                reconcile(data)
                guard externalChange == nil else { return false }
                if !isDirty { return true }
            }
        } catch {
            readFailure(error)
            guard resolving == .missing, externalChange == .missing else { return false }
        }
        guard !closed, prepared == revision else { return false }
        if let automaticMode {
            guard !confirmingClose, UserDefaults.standard.string(forKey: EditorSettings.Key.autoSave) == automaticMode else { return false }
        }
        let saving = text
        do {
            try await host.write(Data(saving.utf8), to: url.path(percentEncoded: false))
            savedText = saving
            snapshot(saving)
            externalChange = nil
            errorMessage = nil
            didSave(url, saving)
            return !isDirty
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

struct DiskConflictView: View {
    let buffer: FileBuffer
    @State private var comparing = false

    var body: some View {
        Text("The file changed on disk. Your edits are still in the editor.")
            .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Button("Compare") { comparing = true }
            .fixedSize()
            .sheet(isPresented: $comparing) {
                if case .conflict(let other) = buffer.externalChange {
                    VStack(spacing: 12) {
                        Text(verbatim: buffer.url.lastPathComponent).font(.headline)
                        HSplitView {
                            version("Editor", buffer.text)
                            version("On Disk", other)
                        }
                        HStack {
                            Button("Cancel") { comparing = false }.keyboardShortcut(.cancelAction)
                            Spacer()
                            Button("Reload from Disk", role: .destructive) {
                                buffer.reloadExternal()
                                comparing = false
                            }
                            Button("Overwrite Disk File", role: .destructive) {
                                comparing = false
                                Task { await buffer.save(formatting: false, resolving: .conflict(other)) }
                            }
                        }
                        .buttonStyle(.glass)
                    }
                    .padding()
                    .frame(minWidth: 620, idealWidth: 900, minHeight: 340, idealHeight: 560)
                }
            }
    }

    private func version(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.subheadline.bold())
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled).fixedSize()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(8)
        .frame(minWidth: 230)
    }
}

/// One file in its tab: the code editor for text, the image itself, or why it can't be shown.
struct FileViewer: View {
    @Environment(\.editorReadingMode) private var readingMode
    @AppStorage(EditorKeymap.storageKey) private var keymap = EditorKeymap()
    private struct ScanKey: Equatable {
        let buffer: ObjectIdentifier
        let revision: Int
        let marks: ObjectIdentifier?
    }
    let url: URL
    /// The project's folder, to show the file's path from it.
    let root: URL
    let files: OpenFiles
    var closeFile: (() -> Void)?
    /// Breakpoints and the debugger's stop in this file.
    var marks: DebugMarks?
    /// The file for the editor chosen in Settings → Editor.
    var editorTarget: EditorTarget?
    /// Run, Debug, Release and Profile for an entry point of the file.
    var entryActions: ((EntryPoint) -> [EntryAction])?
    /// The project's Flutter devices, for the device menu over a Flutter app's file.
    var flutter: FlutterTargets?
    /// The project's language servers, for completions, definitions and problems.
    var languages: ProjectLanguages?
    /// Runs a command in the Run panel: the bar over a pubspec.yaml uses it.
    var run: ((RunConfiguration) -> Void)?
    /// The way to the file's diff while it has changes; nil while it has none.
    var showDiff: (() -> Void)?
    @State private var editorProblem: String?
    @State private var showsHistory = false
    @State private var showsAnnotate = false
    /// Opens another of the project's files in its tab, as a link in a Markdown page does.
    var openFile: (URL) -> Void = { _ in }
    /// Previewed files shown as their source, to edit.
    @State private var sourceShown: Set<URL> = []

    private enum Preview { case markdown, swagger, plantUML, html }

    /// Markdown, HTML, Swagger/OpenAPI descriptions and PlantUML diagrams show as pages first; their source is a
    /// switch away.
    private var preview: Preview? {
        if ["md", "markdown", "mdown", "mkd"].contains(url.pathExtension.lowercased()) { return .markdown }
        if ["html", "htm", "xhtml"].contains(url.pathExtension.lowercased()) { return .html }
        if PlantUML.isDiagram(fileName: url.lastPathComponent) { return .plantUML }
        if let text = files.buffer(url)?.text, OpenAPISpec.isSpec(fileName: url.lastPathComponent, text: text) { return .swagger }
        return nil
    }

    private var isPreviewable: Bool { preview != nil }

    /// The file as its language's formatter has it, in the editor: Undo takes it back.
    private func format(_ languages: ProjectLanguages) async {
        guard let buffer = files.buffer(url) else { return }
        let defaults = UserDefaults.standard
        let tab = defaults.object(forKey: EditorSettings.Key.tabWidth) as? Int ?? EditorSettings.Defaults.tabWidth
        let original = buffer.text
        if let formatted = await languages.format(url, text: original, tabSize: tab, insertSpaces: !defaults.bool(forKey: EditorSettings.Key.indentWithTabs)), buffer.text == original {
            buffer.text = formatted
        }
    }

    /// Renames the symbol at the cursor in every file the server says: open files change in their editors,
    /// the rest on the host.
    private func rename(_ languages: ProjectLanguages) async {
        guard let buffer = files.buffer(url), let cursor = languages.editor(for: url, text: buffer.text)?.cursor,
              let name = TextPrompt.ask(String(localized: "Rename the symbol"), detail: String(localized: "Every use the language server knows of changes too."), value: ""),
              !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        do {
            let edits = try await languages.rename(url, at: cursor, to: name.trimmingCharacters(in: .whitespaces))
            _ = await files.reviewEdits(edits)
            editorProblem = nil
        } catch {
            editorProblem = error.localizedDescription
        }
    }

    /// Where a Flutter app's file is: its package on this Mac, or its folder on another host when it imports Flutter.
    private var flutterPlace: (folder: String, localRoot: URL?)? {
        if files.host is LocalHost {
            return flutterPackageRoot(of: url).map { ($0.path(percentEncoded: false), $0) }
        }
        guard case .text(let buffer)? = files.contents[url], buffer.text.contains("package:flutter/") else { return nil }
        return (url.deletingLastPathComponent().path(percentEncoded: false), nil)
    }

    /// The program's main of the file, else its first test or benchmark: what the bar over the file runs.
    private var entry: EntryPoint? {
        guard case .text(let buffer)? = files.contents[url] else { return nil }
        let found = buffer.entries
        return found.first { $0.kind == .main } ?? found.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if readingMode == nil, let entry, let actions = entryActions?(entry), !actions.isEmpty {
                EntryBar(entry: entry, actions: actions) {
                    if let flutter, url.pathExtension == "dart", let place = flutterPlace {
                        FlutterDeviceMenu(targets: flutter, folder: place.folder, host: files.host, localRoot: place.localRoot)
                    }
                }
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            if readingMode == nil, let run, url.lastPathComponent == "pubspec.yaml", case .text(let buffer)? = files.contents[url] {
                PubspecBar(text: buffer.text, folder: url.deletingLastPathComponent().path(percentEncoded: false), run: run) {
                    Task { await buffer.save() }
                }
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            HStack(spacing: 8) {
                JumpBar(root: root, url: url, isLocal: FileManager.default.fileExists(atPath: root.path(percentEncoded: false)))
                    .help(Text(verbatim: relativePath))
                if let buffer = files.buffer(url) { LocalHistoryButton(buffer: buffer) }
                if let error = files.buffer(url)?.errorMessage {
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(1)
                }
                if let languages, let (spec, _) = languages.main(for: url.path(percentEncoded: false)) {
                    LanguageStatus(spec: spec, url: url, languages: languages, report: languages.problems[url.path(percentEncoded: false)])
                    if languages.status(for: spec, url: url) == .running {
                        ForEach(languages.companions(for: url.path(percentEncoded: false)), id: \.id) { companion in
                            if let state = languages.status(for: companion, url: url), state != .running {
                                LanguageStatus(spec: companion, url: url, languages: languages, report: nil)
                            }
                        }
                        Button { Task { await format(languages) } } label: { Image(systemName: "text.alignleft") }
                            .buttonStyle(.borderless)
                            .keyboardShortcut(keymap.shortcut(.format))
                            .help(keymap.help(.format))
                            .accessibilityLabel("Format the file")
                        Button { languages.editor(for: url, text: files.buffer(url)?.text ?? "")?.showFixesAtCursor() } label: { Image(systemName: "lightbulb") }
                            .buttonStyle(.borderless)
                            .keyboardShortcut(keymap.shortcut(.fixes))
                            .help(keymap.help(.fixes))
                            .accessibilityLabel("Fixes at the cursor")
                        Button { Task { await rename(languages) } } label: { Image(systemName: "character.cursor.ibeam") }
                            .buttonStyle(.borderless)
                            .keyboardShortcut(keymap.shortcut(.rename))
                            .help(keymap.help(.rename))
                            .accessibilityLabel("Rename symbol")
                    }
                }
                if let languages, let buffer = files.buffer(url), !isPreviewable || sourceShown.contains(url) {
                    Button { languages.editor(for: url, text: buffer.text)?.showCompletions() } label: { Image(systemName: "text.badge.plus") }
                        .buttonStyle(.borderless)
                        .keyboardShortcut(keymap.shortcut(.completions))
                        .help(keymap.help(.completions))
                        .accessibilityLabel("Completions at the cursor")
                    EditorSnippetMenu(languages: languages, url: url, buffer: buffer)
                }
                if let editorProblem {
                    Text(verbatim: editorProblem)
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .lineLimit(1)
                }
                Spacer()
                if isPreviewable {
                    Picker("View", selection: Binding(
                        get: { sourceShown.contains(url) },
                        set: { if $0 { sourceShown.insert(url) } else { sourceShown.remove(url) } }
                    )) {
                        Image(systemName: "eye").tag(false).help("Preview")
                        Image(systemName: "pencil").tag(true).help("Edit the source")
                    }
                    .adaptiveSegmentedPicker()
                    .controlSize(.small)
                }
                if let showDiff {
                    Button(action: showDiff) { Image(systemName: "plusminus").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless)
                        .help("Show the Diff")
                        .accessibilityLabel("Show the Diff")
                }
                Button { showsHistory.toggle() } label: {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(showsHistory ? StudioColor.accent : .secondary)
                }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("h", modifiers: [.command, .option])
                    .help("History: the commits that changed this file, in place of it (⌥⌘H)")
                    .accessibilityLabel("History")
                    #if DEBUG
                    // `-StudioHistory YES` opens the open file's history, for screenshots.
                    .task { if UserDefaults.standard.bool(forKey: "StudioHistory") { try? await Task.sleep(for: .seconds(1)); showsHistory = true } }
                    #endif
                Button { showsAnnotate = true } label: { Image(systemName: "person.text.rectangle") }
                    .buttonStyle(.borderless)
                    .help("Annotate: who last changed each line")
                    .accessibilityLabel("Annotate")
                    .sheet(isPresented: $showsAnnotate) {
                        AnnotateSheet(file: url.path(percentEncoded: false), host: files.host) { showsAnnotate = false }
                    }
                    #if DEBUG
                    // `-StudioAnnotate YES` annotates the open file, for screenshots.
                    .task { if UserDefaults.standard.bool(forKey: "StudioAnnotate") { try? await Task.sleep(for: .seconds(1)); showsAnnotate = true } }
                    #endif
                ExternalEditorButton(target: editorTarget, problem: $editorProblem)
                if let buffer = files.buffer(url) {
                    Button("Save") { Task { await buffer.save() } }
                        .controlSize(.small)
                        .keyboardShortcut("s")
                        .disabled(!buffer.isDirty || buffer.externalChange != nil || buffer.savingFile)
                }
                if files.host is LocalHost {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show in Finder")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .studioGlassBar()
            .frame(height: readingMode == nil ? nil : 0).clipped().opacity(readingMode == nil ? 1 : 0)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let buffer = files.buffer(url), let change = buffer.externalChange {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(StudioColor.waiting)
                    switch change {
                    case .conflict:
                        DiskConflictView(buffer: buffer).id(ObjectIdentifier(buffer))
                    case .missing:
                        Text("The file was deleted or moved.")
                        Spacer()
                        Button("Recreate File") { Task { await buffer.save(formatting: false, resolving: change) } }
                    case .unreadable(let reason):
                        Text(verbatim: reason)
                        Spacer()
                        Button("Reload") { Task { await buffer.refresh() } }
                    }
                }
                .disabled(buffer.savingFile)
                .buttonStyle(.glass)
                .controlSize(.small)
                .padding(8)
            }
            if showsHistory {
                FileHistoryView(file: url.path(percentEncoded: false), host: files.host) { showsHistory = false }
                    .id(url)
            } else {
            switch files.contents[url] {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .text(let buffer)? where preview == .markdown && !sourceShown.contains(url):
                MarkdownPreview(text: buffer.text, file: url, host: files.host, open: openFile)
            case .text(let buffer)? where preview == .html && !sourceShown.contains(url):
                HTMLPreview(text: buffer.text, file: url, host: files.host, open: openFile)
            case .text(let buffer)? where preview == .swagger && !sourceShown.contains(url):
                SwaggerPreview(text: buffer.text, file: url)
            case .text(let buffer)? where preview == .plantUML && !sourceShown.contains(url):
                PlantUMLPreview(text: buffer.text, file: url)
            case .text(let buffer)?:
                CodeEditorView(text: Binding(get: { buffer.text }, set: { buffer.text = $0 }), url: url, marks: marks,
                               language: languages?.editor(for: url, text: buffer.text), history: buffer.history,
                               saveFile: { if buffer.isDirty { Task { await buffer.save() } } }, closeFile: closeFile)
                    .id(buffer.diskRevision)
                    .task(id: ScanKey(buffer: ObjectIdentifier(buffer), revision: buffer.revision,
                                      marks: marks.map(ObjectIdentifier.init))) {
                        await buffer.updateEntries()
                        guard !Task.isCancelled else { return }
                        marks?.entryLines = Set(buffer.entries.map(\.line))
                    }
            case .image(let image)?:
                ScrollView([.vertical, .horizontal]) {
                    Image(nsImage: image).padding(16)
                }
            case .binary(let size)?:
                note("A binary file, \(size.formatted(.byteCount(style: .file))).")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unreadable(let message)?:
                if files.host is LocalHost { RecoverHistory(url: url, files: files) }
                Text(verbatim: message)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            }
        }
        .task(id: files.buffer(url).map(ObjectIdentifier.init)) {
            await files.buffer(url)?.watchDisk()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if let buffer = files.buffer(url) { Task { await buffer.refresh() } }
        }
        .onChange(of: url) { showsHistory = false }
    }

    private var relativePath: String {
        let path = url.path(percentEncoded: false)
        let base = root.path(percentEncoded: false)
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : path
    }
}

/// Over a file that can be run by itself — a program's main, a test: Run, Debug, Release and Profile, as
/// go-runner puts them over a Go main.
private struct EntryBar<Trailing: View>: View {
    let entry: EntryPoint
    let actions: [EntryAction]
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                Button(action: action.perform) {
                    Label(label(action), systemImage: action.symbol)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .tint(action.kind == .run ? StudioColor.success : nil)
                .help(action.title)
            }
            Text(verbatim: entry.signature)
                .font(.code(-2))
                .foregroundStyle(.secondary)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
    }

    private func label(_ action: EntryAction) -> LocalizedStringKey {
        switch action.kind {
        case .run: "Run"
        case .debug: "Debug"
        case .release: "Release"
        case .profile: "Profile"
        }
    }
}

/// Over a pubspec.yaml, as the Flutter extension puts them: Get Packages, Upgrade, Outdated and the rest, run in the
/// package's folder with `flutter` for a Flutter package and `dart` for the others; the file is saved first.
private struct PubspecBar: View {
    let text: String
    let folder: String
    let run: (RunConfiguration) -> Void
    let save: () -> Void

    private var isFlutter: Bool { text.contains("sdk: flutter") }
    private var tool: String { isFlutter ? "flutter" : "dart" }
    private var usesBuildRunner: Bool { text.contains("build_runner:") }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            commands.fixedSize(horizontal: true, vertical: false)
            commands.labelStyle(.iconOnly)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .frame(height: 32)
    }

    private var commands: some View {
        HStack(spacing: 6) {
            command("Get Packages", "\(tool) pub get", symbol: "arrow.down.circle", tint: StudioColor.success)
            command("Upgrade", "\(tool) pub upgrade", symbol: "arrow.up.circle")
            command("Outdated", "\(tool) pub outdated", symbol: "clock.badge.exclamationmark")
            Menu {
                Button("Upgrade to Major Versions") { start("\(tool) pub upgrade --major-versions") }
                Button("Downgrade") { start("\(tool) pub downgrade") }
                Button("Show Dependencies") { start("\(tool) pub deps") }
                if usesBuildRunner {
                    Divider()
                    Button("Generate Code (build_runner)") { start("dart run build_runner build --delete-conflicting-outputs") }
                    Button("Watch and Generate (build_runner)") { start("dart run build_runner watch --delete-conflicting-outputs") }
                }
                if isFlutter {
                    Divider()
                    Button("Clean (flutter clean)") { start("flutter clean") }
                    Button("Doctor (flutter doctor)") { start("flutter doctor -v") }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("More pub commands")
            Text(verbatim: isFlutter ? "Flutter" : "Dart")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func command(_ title: LocalizedStringKey, _ line: String, symbol: String, tint: Color? = nil) -> some View {
        Button { start(line) } label: { Label(title, systemImage: symbol) }
            .buttonStyle(.glass)
            .controlSize(.small)
            .tint(tint)
            .help(Text(verbatim: line))
    }

    private func start(_ line: String) {
        save()
        run(RunConfiguration(name: line, source: isFlutter ? .flutter : .dart, steps: [.init(command: line, folder: folder)]))
    }
}

/// The file's language server in its header: its problems once it runs, or that there is none and how to get one.
private struct LanguageStatus: View {
    let spec: LanguageServerSpec
    let url: URL
    let languages: ProjectLanguages
    let report: [EditorProblem]?
    @State private var installing = false

    private var retryButton: some View {
        Button("Retry") { languages.retry(spec, url: url) }
            .controlSize(.mini)
    }

    var body: some View {
        switch languages.status(for: spec, url: url) {
        case .running?:
            let problems = report ?? []
            let errors = problems.filter { $0.severity == .error }.count
            let warnings = problems.filter { $0.severity == .warning }.count
            if errors + warnings > 0 {
                Menu {
                    let issues = problems.filter { $0.severity <= .warning }.sorted {
                        ($0.start.line, $0.start.character) < ($1.start.line, $1.start.character)
                    }
                    ForEach(issues.indices, id: \.self) { i in
                        let issue = issues[i]
                        Button {
                            languages.go(to: EditorLocation(path: url.path(percentEncoded: false), line: issue.start.line, character: issue.start.character))
                        } label: {
                            Label {
                                Text(verbatim: "\(issue.start.line + 1) · " + String(issue.message.prefix(while: { !$0.isNewline }).prefix(120)))
                            } icon: {
                                Image(systemName: issue.severity == .error ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if errors > 0 { Label("\(errors)", systemImage: "xmark.circle.fill").foregroundStyle(StudioColor.failure) }
                        if warnings > 0 { Label("\(warnings)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.waiting) }
                    }
                }
                .font(.caption).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Jump to an error or warning")
            } else {
                Image(systemName: report == nil ? "circle.dotted" : "checkmark.circle")
                    .foregroundStyle(report == nil ? Color.secondary : StudioColor.success)
                    .font(.caption).help(Text(verbatim: spec.title))
            }
        case .starting?:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(verbatim: spec.title).font(.caption).foregroundStyle(.tertiary)
            }
        case .missing(let install)?:
            HStack(spacing: 6) {
                Label { Text(verbatim: spec.title) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .font(.caption).foregroundStyle(.secondary)
                    .help("No language server")
                retryButton
                if install != nil {
                    if installing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Button("Install") {
                            installing = true
                            Task {
                                await languages.install(spec, url: url)
                                installing = false
                            }
                        }
                        .controlSize(.mini)
                        .help(Text(verbatim: install ?? ""))
                    }
                }
            }
            .help(Text(verbatim: spec.title))
        case .failed(let message)?:
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.octagon")
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                retryButton
            }
            .help(Text(verbatim: spec.title + ": " + message))
        case nil:
            EmptyView()
        }
    }
}
