import AgentKit
import Environments
import Store
import StudioArt
import SwiftUI

/// A project's page, laid out like Orca: the conversation with its agents in the middle; on the right its
/// files, with the open one below them, or the project's setup.
struct ProjectView: View {
    let project: Project
    let projects: ProjectList
    let session: AgentSession
    let edit: () -> Void
    @State private var panel = Panel.files
    @State private var openFile: URL?

    private enum Panel: Hashable { case files, project }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: project.name)
                    .font(.title3.weight(.semibold))
                Label { Text(verbatim: project.environment.summary) } icon: { Image(systemName: project.environment.symbol) }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
                    .lineLimit(1)
                Spacer()
                Button("Edit…", action: edit)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            Rectangle()
                .fill(StudioColor.hairline)
                .frame(height: 1)
            HSplitView {
                ChatView(session: session, agents: agents)
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                sidePanel
                    .frame(minWidth: 260, idealWidth: openFile == nil ? 300 : 460, maxWidth: 900, maxHeight: .infinity)
            }
        }
        .onChange(of: project.id) { openFile = nil }
    }

    private var agents: [AgentProfile] {
        let chosen = AgentProfile.builtIn.filter { project.agentIDs.contains($0.id) }
        return chosen.isEmpty ? [.general] : chosen
    }

    /// The folder on this Mac whose files the panel shows.
    private var filesRoot: URL? {
        switch project.environment {
        case .local(let path): URL(filePath: path, directoryHint: .isDirectory)
        case .sandbox:
            FileManager.default.fileExists(atPath: ProjectSandbox(project: project).hostFolder.path) ? ProjectSandbox(project: project).hostFolder : nil
        case .ssh: nil
        }
    }

    private var sidePanel: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $panel) {
                Text("Files").tag(Panel.files)
                Text("Project").tag(Panel.project)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            switch panel {
            case .files:
                if let root = filesRoot {
                    VSplitView {
                        FileTree(root: root, selection: $openFile)
                            .frame(minHeight: 120, maxHeight: .infinity)
                        if let openFile {
                            FileViewer(url: openFile) { self.openFile = nil }
                                .frame(minHeight: 200, idealHeight: 420, maxHeight: .infinity)
                        }
                    }
                } else {
                    note("The files of an SSH project show here once SSH arrives (stage 3.5).")
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .project:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        EnvironmentCard(project: project, projects: projects)
                        if project.environment.kind == .sandbox {
                            SandboxPanel(project: project)
                        }
                        ChipGroup(title: "Agents", items: project.agentIDs.map { "@\($0)" }, empty: "No agents")
                        ChipGroup(title: "MCP servers", items: project.mcpServers.map(\.name), empty: "None")
                    }
                    .padding(12)
                }
            }
        }
        .background(.quaternary.opacity(0.15))
    }
}

/// Where the project's code comes from, and where its files live and its commands run.
private struct EnvironmentCard: View {
    let project: Project
    let projects: ProjectList

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: project.environment.symbol)
                .font(.title2)
                .foregroundStyle(StudioColor.accent)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 6) {
                Text(project.environment.kindTitle)
                    .font(.body.weight(.semibold))
                Text(verbatim: project.environment.summary)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .truncationMode(.middle)
                    .lineLimit(1)
                Text(verbatim: project.source.summary)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                if project.environment.kind == .ssh {
                    Text("Agents start working here with stage 3.5.")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                }
            }
            Spacer()
            if projects.localFolder(of: project) != nil {
                Button("Show in Finder") { projects.revealInFinder(project) }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct ChipGroup: View {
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
                HStack(spacing: 6) {
                    ForEach(items, id: \.self) { item in
                        Text(verbatim: item)
                            .font(.callout)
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
    /// Where the files are, in one line, with the home folder shortened to `~`.
    var summary: String {
        switch self {
        case .local(let path): (path as NSString).abbreviatingWithTildeInPath
        case .ssh(let host, let path): "\(host):\(path)"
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
        case .local: "folder"
        case .ssh: "server.rack"
        case .sandbox: "shippingbox"
        }
    }
}

extension ProjectSource {
    var summary: String {
        switch self {
        case .folder(let path): String(localized: "From the folder \((path as NSString).abbreviatingWithTildeInPath)")
        case .repository(let url): String(localized: "From \(url)")
        }
    }
}
