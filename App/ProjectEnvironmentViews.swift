#if !EDITOR_ONLY
import AgentKit
import MCPKit
import TaskSources
#endif
import AppKit
import CodeEditing
import Debugging
import Environments
import Running
import LanguageServers
import Store
import StudioArt
import SwiftUI

/// Where the project's code comes from, and where its files live and its commands run.
struct EnvironmentCard: View {
    let project: Project
    let projects: ProjectList
    @State private var showsAll = false
    static let fewRepositories = 6

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: project.environment.symbol)
                .font(.title2)
                .foregroundStyle(StudioColor.accent)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 6) {
                Text(project.environment.kindTitle)
                    .font(.body.weight(.semibold))
                // The summary repeats the kind on this Mac; elsewhere it names the host or the kit.
                if project.environment.kind != .local {
                    Text(verbatim: project.environment.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                // One line a repository, its path on hover: fifteen with their paths filled the panel. Past a few,
                // the rest behind "All N".
                let shown = showsAll || project.repositories.count <= Self.fewRepositories
                    ? project.repositories : Array(project.repositories.prefix(Self.fewRepositories - 1))
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(shown) { repository in
                        let place = repository.path.isEmpty ? repository.source.summary : (repository.path as NSString).abbreviatingWithTildeInPath
                        Label(repository.name, systemImage: repository.source.symbol)
                            .font(.callout)
                            .lineLimit(1)
                            .help(Text(verbatim: place))
                            .contextMenu {
                                Button("Copy Path") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(repository.path.isEmpty ? place : repository.path, forType: .string)
                                }
                            }
                    }
                    if project.repositories.count > Self.fewRepositories {
                        Button { withAnimation(.snappy) { showsAll.toggle() } } label: { showsAll ? Text("Fewer") : Text("All \(project.repositories.count)") }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            Spacer()
            if !project.localFolders.isEmpty {
                #if !EDITOR_ONLY
                OpenInEditorButton(folders: project.localFolders)
                #endif
                Button { projects.revealInFinder(project) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
                    .accessibilityLabel("Show in Finder")
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct ChipGroup: View {
    let title: LocalizedStringKey
    let items: [String]
    let empty: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            if items.isEmpty {
                Text(empty)
                    .foregroundStyle(.secondary)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(items, id: \.self) { item in
                        Text(verbatim: item)
                            .font(.callout)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ProjectEnvironment {
    /// Where the project runs, in one line.
    var summary: String {
        switch self {
        case .local: String(localized: "This Mac")
        case .ssh(let host, let login): "ssh · \(login?.user.map { "\($0)@" } ?? "")\(host)"
        case .sandbox(let kit): "sbx · \(kit.isEmpty ? "shell" : kit)"
        }
    }

    var kindTitle: LocalizedStringKey {
        switch self {
        case .local: "This Mac"
        case .ssh: "SSH"
        case .sandbox: "Docker Sandbox"
        }
    }

    var symbol: String {
        switch self {
        case .local: "laptopcomputer"
        case .ssh: "server.rack"
        case .sandbox: "checkerboard.shield"
        }
    }
}

extension ProjectSource {
    var symbol: String {
        switch self {
        case .folder: "folder"
        case .repository: "arrow.triangle.branch"
        }
    }

    var summary: String {
        switch self {
        case .folder(let path): String(localized: "From the folder \((path as NSString).abbreviatingWithTildeInPath)")
        case .repository(let url): String(localized: "From \(url)")
        }
    }
}

#if !EDITOR_ONLY
/// The project's MCP servers and how each is doing: connecting, its tool count, or why it failed.
struct MCPStatusList: View {
    let servers: [MCPServerConfig]
    let mcp: ProjectMCP

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MCP servers")
                    .font(.headline)
                Spacer()
                if !servers.isEmpty {
                    Button("Reconnect") { mcp.reconnect() }
                        .controlSize(.small)
                }
            }
            if servers.isEmpty {
                Text("None. Add servers in Edit Project…")
                    .foregroundStyle(.secondary)
            }
            ForEach(servers) { server in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        statusMark(mcp.statuses[server.name])
                        Text(verbatim: server.name)
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text(statusText(mcp.statuses[server.name], complete: server.isComplete))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if case .failed(let reason)? = mcp.statuses[server.name] {
                        Text(verbatim: reason)
                            .font(.code(-2))
                            .foregroundStyle(StudioColor.failure)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    @ViewBuilder private func statusMark(_ status: MCPHub.Status?) -> some View {
        switch status {
        case .connecting?: ProgressView().controlSize(.mini)
        case .connected?: Circle().fill(StudioColor.success).frame(width: 8, height: 8)
        case .idle?: Circle().strokeBorder(StudioColor.success, lineWidth: 1.5).frame(width: 8, height: 8)
        case .failed?: Circle().fill(StudioColor.failure).frame(width: 8, height: 8)
        case nil: Circle().strokeBorder(.secondary, lineWidth: 1).frame(width: 8, height: 8)
        }
    }

    private func statusText(_ status: MCPHub.Status?, complete: Bool) -> LocalizedStringKey {
        switch status {
        case .connecting?: "Connecting…"
        case .connected(let tools)?: "Tools: \(tools)"
        case .idle(let tools)?: "Tools: \(tools) · starts when called"
        case .failed?: "Didn’t start"
        case nil: complete ? "Not started" : "Incomplete"
        }
    }
}
#endif

/// A menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(runHandler), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func runHandler() { handler() }
}

/// Views left to right, on as many lines as they need.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var centerVertically = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: subviews, width: proposal.width ?? .infinity)
        let width = rows.map { row in row.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(row.count - 1, 0)) }.max() ?? 0
        let height = rows.map { $0.map(\.height).max() ?? 0 }.reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        var index = 0
        for row in rows(for: subviews, width: bounds.width) {
            var x = bounds.minX
            let height = row.map(\.height).max() ?? 0
            for size in row {
                let offset = centerVertically ? (height - size.height) / 2 : 0
                subviews[index].place(at: CGPoint(x: x, y: y + offset), proposal: ProposedViewSize(size))
                x += size.width + spacing
                index += 1
            }
            y += height + spacing
        }
    }

    private func rows(for subviews: Subviews, width: CGFloat) -> [[CGSize]] {
        var rows: [[CGSize]] = [[]]
        var lineWidth: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width > width
                ? subview.sizeThatFits(ProposedViewSize(width: max(0, width), height: nil))
                : ideal
            if !rows[rows.count - 1].isEmpty, lineWidth + spacing + size.width > width {
                rows.append([])
                lineWidth = 0
            }
            lineWidth += (rows[rows.count - 1].isEmpty ? 0 : spacing) + size.width
            rows[rows.count - 1].append(size)
        }
        return rows
    }
}

/// One thing to do with an entry point, for its gutter menu and the bar over its file.
struct EntryAction {
    enum Kind { case run, debug, release, profile }
    let kind: Kind
    let title: String
    let symbol: String
    let perform: () -> Void
}
