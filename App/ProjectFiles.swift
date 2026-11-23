import AppKit
import CodeEditing
import Observation
import StudioArt
import SwiftUI

/// The project's files as a tree, read lazily: a folder's contents load when it is opened. A project with
/// several repositories shows each as a folder at the top, open from the start.
struct FileTree: View {
    let roots: [URL]
    @Binding var selection: URL?
    @State private var expanded: Set<URL> = []
    @State private var children: [URL: [FileEntry]] = [:]

    /// Folders that are tools' output rather than the project's own files.
    static let skipped: Set<String> = [".git", ".DS_Store", "node_modules", ".build", "DerivedData", ".swiftpm", "build", "dist", "target", ".gradle", ".idea", "Pods", "__pycache__", ".venv"]

    var body: some View {
        List(selection: $selection) {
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
                    Image(systemName: row.entry.symbol)
                        .foregroundStyle(row.entry.isFolder ? StudioColor.accent : .secondary)
                        .frame(width: 16)
                    Text(verbatim: row.entry.url.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.leading, CGFloat(row.depth) * 14)
                .contentShape(Rectangle())
                .onTapGesture { open(row.entry) }
                .tag(row.entry.url)
                .contextMenu {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([row.entry.url]) }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .task(id: roots) {
            expanded = roots.count > 1 ? Set(roots) : []
            children = [:]
            for root in roots { load(root) }
        }
    }

    private struct Row {
        let entry: FileEntry
        let depth: Int
    }

    /// The visible rows: the root's entries and, under each open folder, its own.
    private var rows: [Row] {
        var result: [Row] = []
        func add(_ folder: URL, depth: Int) {
            for entry in children[folder] ?? [] {
                result.append(Row(entry: entry, depth: depth))
                if entry.isFolder, expanded.contains(entry.url) { add(entry.url, depth: depth + 1) }
            }
        }
        if roots.count == 1, let root = roots.first {
            add(root, depth: 0)
        } else {
            for root in roots {
                result.append(Row(entry: FileEntry(url: root, isFolder: true), depth: 0))
                if expanded.contains(root) { add(root, depth: 1) }
            }
        }
        return result
    }

    private func open(_ entry: FileEntry) {
        if entry.isFolder {
            if expanded.contains(entry.url) {
                expanded.remove(entry.url)
            } else {
                expanded.insert(entry.url)
                if children[entry.url] == nil { load(entry.url) }
            }
        } else {
            selection = entry.url
        }
    }

    private func load(_ folder: URL) {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
        children[folder] = urls
            .filter { !Self.skipped.contains($0.lastPathComponent) }
            .map { FileEntry(url: $0, isFolder: (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) }
            .sorted { ($0.isFolder ? 0 : 1, $0.url.lastPathComponent.lowercased()) < ($1.isFolder ? 0 : 1, $1.url.lastPathComponent.lowercased()) }
    }
}

struct FileEntry: Hashable {
    let url: URL
    let isFolder: Bool

    var symbol: String {
        if isFolder { return "folder" }
        switch url.pathExtension.lowercased() {
        case "swift", "go", "rs", "c", "cc", "cpp", "h", "m", "cs", "ts", "tsx", "js", "jsx", "py", "dart", "kt", "java": return "chevron.left.forwardslash.chevron.right"
        case "md", "txt", "rtf": return "doc.text"
        case "json", "yaml", "yml", "toml", "plist", "xml", "xcstrings": return "curlybraces"
        case "png", "jpg", "jpeg", "gif", "heic", "svg", "webp", "icns": return "photo"
        case "sh", "zsh", "bash": return "terminal"
        default: return "doc"
        }
    }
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
    private(set) var contents: [URL: Content] = [:]

    func open(_ url: URL) {
        if !urls.contains(url) { urls.append(url) }
        guard contents[url] == nil else { return }
        Task {
            let read = await Task.detached { Self.read(url) }.value
            contents[url] = switch read {
            case .text(let text): .text(FileBuffer(url: url, text: text))
            case .image(let data): NSImage(data: data).map { .image($0) } ?? .unreadable(String(localized: "The image can’t be read."))
            case .binary(let size): .binary(size: size)
            case .unreadable(let message): .unreadable(message)
            }
        }
    }

    func close(_ url: URL) {
        urls.removeAll { $0 == url }
        contents[url] = nil
    }

    func closeAll() {
        urls = []
        contents = [:]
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

    private nonisolated static func read(_ url: URL) -> Read {
        if ["png", "jpg", "jpeg", "gif", "heic", "webp", "icns", "tiff", "bmp"].contains(url.pathExtension.lowercased()),
           let data = try? Data(contentsOf: url) {
            return .image(data)
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 8_000_000) ?? Data()
            if data.prefix(8000).contains(0) {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? data.count
                return .binary(size: size)
            }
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
    let url: URL
    var text: String
    private(set) var savedText: String
    private(set) var errorMessage: String?

    init(url: URL, text: String) {
        self.url = url
        self.text = text
        self.savedText = text
    }

    var isDirty: Bool { text != savedText }

    /// Writes the editor's text to disk; returns whether it was saved.
    @discardableResult
    func save() -> Bool {
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            savedText = text
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

/// One file in its tab: the code editor for text, the image itself, or why it can't be shown.
struct FileViewer: View {
    let url: URL
    /// The project's folder, to show the file's path from it.
    let root: URL
    let files: OpenFiles

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: relativePath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
                if let error = files.buffer(url)?.errorMessage {
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(1)
                }
                Spacer()
                if let buffer = files.buffer(url) {
                    Button("Save") { buffer.save() }
                        .controlSize(.small)
                        .keyboardShortcut("s")
                        .disabled(!buffer.isDirty)
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show in Finder")
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .help("Open in its app")
                .accessibilityLabel("Open in its app")
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch files.contents[url] {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .text(let buffer)?:
                CodeEditorView(text: Binding(get: { buffer.text }, set: { buffer.text = $0 }), url: url)
            case .image(let image)?:
                ScrollView([.vertical, .horizontal]) {
                    Image(nsImage: image).padding(16)
                }
            case .binary(let size)?:
                note("A binary file, \(size.formatted(.byteCount(style: .file))).")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unreadable(let message)?:
                Text(verbatim: message)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var relativePath: String {
        let path = url.path(percentEncoded: false)
        let base = root.path(percentEncoded: false)
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : path
    }
}
