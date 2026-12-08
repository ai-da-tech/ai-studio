import AppKit
import StudioArt
import SwiftUI

/// Where the open file is, as Xcode's jump bar shows it: the repository, each folder down to the file, each with its
/// icon and a chevron between. A click on a folder shows it in Finder when it is on this Mac.
struct JumpBar: View {
    let root: URL
    let url: URL
    /// Whether the files are on this Mac, so a folder can be shown in Finder.
    var isLocal = true

    private var components: [(name: String, url: URL, isFolder: Bool)] {
        let base = root.standardizedFileURL.pathComponents
        let path = url.standardizedFileURL.pathComponents
        guard path.starts(with: base) else { return [(url.lastPathComponent, url, false)] }
        var found: [(name: String, url: URL, isFolder: Bool)] = [(root.lastPathComponent, root, true)]
        var current = root
        for (index, name) in path.dropFirst(base.count).enumerated() {
            current = current.appending(path: name)
            found.append((name, current, index < path.count - base.count - 1))
        }
        return found
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(components.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    Image(systemName: "chevron.compact.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                Button {
                    if isLocal, part.isFolder { NSWorkspace.shared.activateFileViewerSelecting([part.url]) }
                } label: {
                    HStack(spacing: 4) {
                        if index == 0 {
                            Image(systemName: "shippingbox.fill").foregroundStyle(.blue)
                        } else if part.isFolder {
                            Image(systemName: "folder.fill").foregroundStyle(.blue.opacity(0.85))
                        } else {
                            FileIcon(fileName: part.name, size: 13)
                        }
                        Text(verbatim: part.name)
                            .foregroundStyle(part.isFolder ? .secondary : .primary)
                    }
                    .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help(part.isFolder && isLocal ? Text("Show in Finder") : Text(verbatim: part.url.path(percentEncoded: false)))
            }
        }
        .font(.system(size: 12))
        .imageScale(.small)
        .truncationMode(.head)
    }
}

/// The navigator's panes as Xcode switches them: a row of icons, the chosen one in the accent colour.
struct NavigatorBar<Pane: Hashable>: View {
    struct Item {
        let pane: Pane
        let symbol: String
        let title: LocalizedStringKey
    }

    @Binding var selection: Pane
    let items: [Item]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.pane) { item in
                Button {
                    selection = item.pane
                } label: {
                    Image(systemName: item.symbol)
                        .font(.system(size: 13))
                        .frame(width: 30, height: 24)
                        .foregroundStyle(selection == item.pane ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .background(selection == item.pane ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(item.title))
                .accessibilityLabel(Text(item.title))
                .accessibilityAddTraits(selection == item.pane ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
}
