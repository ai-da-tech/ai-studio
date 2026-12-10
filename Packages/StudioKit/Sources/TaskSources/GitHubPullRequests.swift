import Foundation
import Store

/// A repository's open pull requests that wait: for a review (not approved yet, drafts left out), or for the
/// changes a reviewer asked for — with the reviewers' words in the task, so an agent can act on them.
struct GitHubPullRequests: ItemReader {
    let api: GitHubAPI
    let waitingFor: TaskSourceConfig.PullRequestWait
    let labels: [String]
    /// For reviews, whose review is asked for; for changes, whose pull requests.
    let assignee: String?

    func open() async throws -> [SourceItem] {
        var terms = ["repo:\(api.repository)", "is:pr", "is:open"]
        switch waitingFor {
        case .review: terms += ["draft:false", "-review:approved"]
        case .changes: terms.append("review:changes_requested")
        }
        terms += labels.map { "label:\"\($0)\"" }
        if let assignee, !assignee.isEmpty {
            terms.append(waitingFor == .review ? "review-requested:\(assignee)" : "author:\(assignee)")
        }
        let found = try await api.get("search/issues", query: [
            URLQueryItem(name: "q", value: terms.joined(separator: " ")), URLQueryItem(name: "per_page", value: "100"),
        ])
        let pulls = (found as? [String: Any])?["items"] as? [[String: Any]] ?? []
        var items: [SourceItem] = []
        for pull in pulls {
            guard let number = pull["number"] as? Int, let title = pull["title"] as? String else { continue }
            items.append(try await item(number: number, title: title, body: pull["body"] as? String ?? "",
                                        url: pull["html_url"] as? String ?? "", isOpen: true))
        }
        return items
    }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let number = number(in: reference), let pull = try await api.find("pulls/\(number)") else { return nil }
        var isOpen = pull["state"] as? String == "open"
        if isOpen {
            let state = try await reviewState(number)
            isOpen = switch waitingFor {
            case .review: !state.approved && pull["draft"] as? Bool != true
            case .changes: state.changesAsked
            }
        }
        let item = try await item(number: number, title: pull["title"] as? String ?? "", body: pull["body"] as? String ?? "",
                                  url: pull["html_url"] as? String ?? "", isOpen: isOpen, withReviews: isOpen)
        // Closed without merging: the pull request was dropped.
        guard pull["state"] as? String == "closed", pull["merged_at"] == nil || pull["merged_at"] is NSNull else { return item }
        return SourceItem(reference: item.reference, title: item.title, details: item.details, url: item.url, isOpen: false, isCancelled: true)
    }

    private func item(number: Int, title: String, body: String, url: String, isOpen: Bool, withReviews: Bool = true) async throws -> SourceItem {
        var details = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if waitingFor == .changes, withReviews {
            let feedback = try await feedback(number)
            if !feedback.isEmpty { details += (details.isEmpty ? "" : "\n\n") + "What the reviewers asked:\n" + feedback }
        }
        let prompt = waitingFor == .review
            ? "Review this pull request: read its diff and say what should change."
            : "Make the changes the reviewers asked for on this pull request's branch."
        details += (details.isEmpty ? "" : "\n\n") + prompt + "\nGitHub pull request: \(url)"
        let reference = "\(api.repository)#\(number)"
        return SourceItem(reference: reference, title: (waitingFor == .review ? "Review: " : "Address review: ") + title,
                          details: details, url: url, isOpen: isOpen)
    }

    /// Each reviewer's latest say: approved, or changes asked.
    private func reviewState(_ number: Int) async throws -> (approved: Bool, changesAsked: Bool) {
        let reviews = try await api.get("repos/\(api.repository)/pulls/\(number)/reviews", query: [URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        var latest: [String: String] = [:]
        for review in reviews {
            guard let user = (review["user"] as? [String: Any])?["login"] as? String, let state = review["state"] as? String,
                  state == "APPROVED" || state == "CHANGES_REQUESTED" || state == "DISMISSED" else { continue }
            latest[user] = state
        }
        let changesAsked = latest.values.contains("CHANGES_REQUESTED")
        return (latest.values.contains("APPROVED") && !changesAsked, changesAsked)
    }

    /// The reviews that asked for changes and the comments on lines, newest last, cut to a readable size.
    private func feedback(_ number: Int) async throws -> String {
        var lines: [String] = []
        let reviews = try await api.get("repos/\(api.repository)/pulls/\(number)/reviews", query: [URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        for review in reviews where review["state"] as? String == "CHANGES_REQUESTED" {
            let body = (review["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let user = (review["user"] as? [String: Any])?["login"] as? String ?? "?"
            if !body.isEmpty { lines.append("- @\(user): \(body)") }
        }
        let comments = try await api.get("repos/\(api.repository)/pulls/\(number)/comments", query: [URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        for comment in comments.suffix(30) {
            let body = (comment["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let user = (comment["user"] as? [String: Any])?["login"] as? String ?? "?"
            let place = (comment["path"] as? String).map { path in path + ((comment["line"] as? Int).map { ":\($0)" } ?? "") } ?? ""
            lines.append("- @\(user)\(place.isEmpty ? "" : " on " + place): \(body)")
        }
        let text = lines.joined(separator: "\n")
        return text.count > 8_000 ? String(text.prefix(8_000)) + "…" : text
    }
}
