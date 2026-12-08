import Store
import StudioArt
import SwiftUI

/// Where a task came from, at a glance: the tracker by its colour, what kind of item by the shape — an issue,
/// a merge or pull request, a failing pipeline — and the repository's short name before the item's number.
struct TaskOrigin {
    let symbol: String
    let color: Color
    /// `shine !7318`: the repository's last name and the item's number.
    let label: String
    /// `GitLab merge request base/lime/lime-shine/shine!7318`.
    let help: String

    init?(_ task: ProjectTask, sources: [TaskSourceConfig]) {
        guard case .item(let sourceID, let reference, _) = task.source, let number = task.source.label else { return nil }
        let kind = sources.first { $0.id == sourceID }?.kind
        let path = reference.lastIndex(where: { $0 == "#" || $0 == "!" }).map { String(reference[..<$0]) } ?? ""
        let repository = path.split(separator: "/").last.map(String.init) ?? ""
        label = number == "CI" || repository.isEmpty ? [repository, number].filter { !$0.isEmpty }.joined(separator: " ") : "\(repository) \(number)"
        switch kind {
        case .githubIssues?:
            (symbol, color, help) = ("smallcircle.filled.circle", Self.github, String(localized: "GitHub issue \(reference)"))
        case .githubPullRequests?:
            (symbol, color, help) = ("arrow.triangle.pull", Self.github, String(localized: "GitHub pull request \(reference)"))
        case .githubFailingCI?:
            (symbol, color, help) = ("xmark.octagon.fill", Self.github, String(localized: "Failing GitHub Actions in \(path)"))
        case .gitlabIssues?:
            (symbol, color, help) = ("smallcircle.filled.circle", Self.gitlab, String(localized: "GitLab issue \(reference)"))
        case .gitlabMergeRequests?:
            (symbol, color, help) = ("arrow.triangle.pull", Self.gitlab, String(localized: "GitLab merge request \(reference)"))
        case .jira?:
            (symbol, color, help) = ("checkmark.square.fill", Self.jira, String(localized: "Jira issue \(reference)"))
        case .linear?:
            (symbol, color, help) = ("circle.dashed.inset.filled", Self.linear, String(localized: "Linear issue \(reference)"))
        case nil:
            (symbol, color, help) = ("link", .secondary, reference)
        }
    }

    // The trackers' own colours, so a glance tells them apart.
    static let gitlab = Color(red: 0.99, green: 0.43, blue: 0.15)
    static let github = Color(white: 0.62)
    static let jira = Color(red: 0.15, green: 0.52, blue: 1.0)
    static let linear = Color(red: 0.37, green: 0.42, blue: 0.82)
}

/// The origin as a row shows it: the tracker's mark and `shine !7318`.
struct TaskOriginBadge: View {
    let origin: TaskOrigin

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: origin.symbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(origin.color)
            Text(verbatim: origin.label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .help(Text(verbatim: origin.help))
    }
}
