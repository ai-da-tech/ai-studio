import Store
import StudioArt
import SwiftUI

/// Where a task came from, at a glance: the tracker by its colour, what kind of item by the shape — an issue,
/// a merge or pull request, a failing pipeline — and the repository's short name before the item's number.
struct TaskOrigin {
    let symbol: String
    let color: Color
    /// The tracker by name — GitLab, GitHub, Jira, Linear — so the tag needs no legend.
    let tracker: String
    /// What the item is, in a word: Issue, MR, PR, CI.
    let kind: String
    /// `shine !7318`: the repository's last name and the item's number.
    let label: String
    /// `GitLab merge request base/lime/lime-shine/shine!7318`.
    let help: String

    init?(_ task: ProjectTask, sources: [TaskSourceConfig]) {
        guard case .item(let sourceID, let reference, _) = task.source, let number = task.source.label else { return nil }
        let sourceKind = sources.first { $0.id == sourceID }?.kind
        let path = reference.lastIndex(where: { $0 == "#" || $0 == "!" }).map { String(reference[..<$0]) } ?? ""
        let repository = path.split(separator: "/").last.map(String.init) ?? ""
        label = number == "CI" || repository.isEmpty ? [repository, number].filter { !$0.isEmpty }.joined(separator: " ") : "\(repository) \(number)"
        switch sourceKind {
        case .githubIssues?:
            (symbol, tracker, kind, color, help) = ("smallcircle.filled.circle", "GitHub", String(localized: "Issue"), Self.github, String(localized: "GitHub issue \(reference)"))
        case .githubPullRequests?:
            (symbol, tracker, kind, color, help) = ("arrow.triangle.pull", "GitHub", "PR", Self.github, String(localized: "GitHub pull request \(reference)"))
        case .githubFailingCI?:
            (symbol, tracker, kind, color, help) = ("xmark.octagon.fill", "GitHub", "CI", Self.github, String(localized: "Failing GitHub Actions in \(path)"))
        case .gitlabIssues?:
            (symbol, tracker, kind, color, help) = ("smallcircle.filled.circle", "GitLab", String(localized: "Issue"), Self.gitlab, String(localized: "GitLab issue \(reference)"))
        case .gitlabMergeRequests?:
            (symbol, tracker, kind, color, help) = ("arrow.triangle.pull", "GitLab", "MR", Self.gitlab, String(localized: "GitLab merge request \(reference)"))
        case .jira?:
            (symbol, tracker, kind, color, help) = ("checkmark.square.fill", "Jira", "", Self.jira, String(localized: "Jira issue \(reference)"))
        case .linear?:
            (symbol, tracker, kind, color, help) = ("circle.dashed.inset.filled", "Linear", "", Self.linear, String(localized: "Linear issue \(reference)"))
        case nil:
            (symbol, tracker, kind, color, help) = ("link", "", "", .secondary, reference)
        }
    }

    // The trackers' own colours, so a glance tells them apart.
    static let gitlab = Color(red: 0.99, green: 0.43, blue: 0.15)
    static let github = Color(white: 0.62)
    static let jira = Color(red: 0.15, green: 0.52, blue: 1.0)
    static let linear = Color(red: 0.37, green: 0.42, blue: 0.82)
}

/// The origin as a row shows it: a tag in the tracker's colour naming it and the kind of item — "GitLab MR",
/// "Jira" — then `shine !7318`.
struct TaskOriginBadge: View {
    let origin: TaskOrigin

    var body: some View {
        HStack(spacing: 4) {
            if !origin.tracker.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: origin.symbol)
                    Text(verbatim: [origin.tracker, origin.kind].filter { !$0.isEmpty }.joined(separator: " "))
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(origin.color)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(origin.color.opacity(0.15), in: Capsule())
                .fixedSize()
            } else {
                Image(systemName: origin.symbol)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(origin.color)
            }
            Text(verbatim: origin.label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(Text(verbatim: origin.help))
    }
}
