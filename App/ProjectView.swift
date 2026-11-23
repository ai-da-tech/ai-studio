import Store
import StudioArt
import SwiftUI

/// A project's page: its name and folder, where it runs, then its tasks.
struct ProjectView: View {
    let project: Project
    let projects: ProjectList

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: project.name)
                    .font(.title3.weight(.semibold))
                Text(verbatim: project.environment.displayPath)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
                    .lineLimit(1)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            Rectangle()
                .fill(StudioColor.hairline)
                .frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    EnvironmentCard(project: project, projects: projects)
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

/// Where the project's files live and its commands run.
private struct EnvironmentCard: View {
    let project: Project
    let projects: ProjectList

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: project.environment.symbol)
                .font(.title2)
                .foregroundStyle(StudioColor.accent)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(project.environment.kindTitle)
                    .font(.body.weight(.semibold))
                Text(verbatim: project.environment.displayPath)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .truncationMode(.middle)
                    .lineLimit(1)
            }
            Spacer()
            Button("Show in Finder") { projects.revealInFinder(project) }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

extension ProjectEnvironment {
    /// The path with the home folder shortened to `~`.
    var displayPath: String {
        switch self {
        case .local(let path): (path as NSString).abbreviatingWithTildeInPath
        }
    }

    var kindTitle: LocalizedStringKey {
        switch self {
        case .local: "This Mac"
        }
    }

    var symbol: String {
        switch self {
        case .local: "laptopcomputer"
        }
    }
}
