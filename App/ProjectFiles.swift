import AppKit
import StudioArt
import SwiftUI

/// The project's files as a tree, read lazily: a folder's contents load when it is opened.
struct FileTree: View {
    let root: URL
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
        .task(id: root) {
            expanded = []
            children = [:]
            load(root)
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
        add(root, depth: 0)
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

/// One file, read-only: text with line numbers, or the image itself.
struct FileViewer: View {
    let url: URL
    let close: () -> Void
    @State private var content: Content?

    private enum Content {
        case text(lines: [String], truncated: Bool)
        case image(NSImage)
        case binary(size: Int)
        case unreadable(String)
    }

    /// Larger files show only their start, to keep the view quick.
    private static let lineLimit = 4000

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: FileEntry(url: url, isFolder: false).symbol)
                    .foregroundStyle(.secondary)
                Text(verbatim: url.lastPathComponent)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .help("Open in its app")
                .accessibilityLabel("Open in its app")
                Button(action: close) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help("Close")
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                switch content {
                case nil:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .text(let lines, let truncated):
                    ScrollView([.vertical, .horizontal]) {
                        HStack(alignment: .top, spacing: 12) {
                            Text(verbatim: (1...max(lines.count, 1)).map(String.init).joined(separator: "\n"))
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.trailing)
                            Text(verbatim: lines.joined(separator: "\n") + (truncated ? "\n…" : ""))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .lineSpacing(2)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .image(let image):
                    ScrollView([.vertical, .horizontal]) {
                        Image(nsImage: image)
                            .padding(12)
                    }
                case .binary(let size):
                    note("A binary file, \(size.formatted(.byteCount(style: .file))).")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .unreadable(let message):
                    Text(verbatim: message)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: url) { content = Self.read(url) }
    }

    private static func read(_ url: URL) -> Content {
        if ["png", "jpg", "jpeg", "gif", "heic", "webp", "icns", "tiff", "bmp"].contains(url.pathExtension.lowercased()),
           let image = NSImage(contentsOf: url) {
            return .image(image)
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 2_000_000) ?? Data()
            if data.prefix(8000).contains(0) {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? data.count
                return .binary(size: size)
            }
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            return .text(lines: Array(lines.prefix(lineLimit)), truncated: lines.count > lineLimit || data.count == 2_000_000)
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}
