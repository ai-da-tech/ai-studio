import AgentKit
import Store
import StudioArt
import SwiftUI

/// A project's page: where its code comes from and where it runs, who works on it, then its tasks.
struct ProjectView: View {
    let project: Project
    let projects: ProjectList
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: project.name)
                    .font(.title3.weight(.semibold))
                Text(verbatim: project.environment.summary)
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
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    EnvironmentCard(project: project, projects: projects)
                    if project.environment.kind == .sandbox {
                        SandboxPanel(project: project)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        ChipGroup(title: "Agents", items: project.agentIDs.map { "@\($0)" }, empty: "No agents")
                        ChipGroup(title: "MCP servers", items: project.mcpServers.map(\.name), empty: "None")
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Tasks")
                            .font(.headline)
                        VStack(spacing: 12) {
                            HaloMark()
                                .frame(width: 36, height: 36)
                                .opacity(0.8)
                            Text("Tasks and @lead arrive with stage 3.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
                    }
                }
                .frame(maxWidth: 820, alignment: .leading)
                .padding(24)
            }
        }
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
