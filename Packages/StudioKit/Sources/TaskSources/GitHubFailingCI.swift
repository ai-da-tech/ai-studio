import Foundation
import Store

/// GitHub Actions workflows whose latest finished run on a branch failed: a task per workflow, with the run,
/// the commit and the jobs and steps that failed; done once a later run passes.
struct GitHubFailingCI: ItemReader {
    let api: GitHubAPI
    /// The default branch when empty.
    let branch: String

    private static let failures: Set<String> = ["failure", "timed_out", "startup_failure"]

    func open() async throws -> [SourceItem] {
        let branch = try await resolvedBranch()
        let found = try await api.get("repos/\(api.repository)/actions/runs", query: [
            URLQueryItem(name: "branch", value: branch), URLQueryItem(name: "status", value: "completed"),
            URLQueryItem(name: "per_page", value: "100"),
        ])
        let runs = (found as? [String: Any])?["workflow_runs"] as? [[String: Any]] ?? []
        // Newest first: the first run of each workflow is its latest.
        var seen: Set<Int> = []
        var items: [SourceItem] = []
        for run in runs {
            // Dependabot's update jobs (`dynamic`) aren't the project's workflows.
            guard run["event"] as? String != "dynamic", let workflow = run["workflow_id"] as? Int, seen.insert(workflow).inserted else { continue }
            if Self.failures.contains(run["conclusion"] as? String ?? "") {
                items.append(try await item(run, workflow: workflow, branch: branch, isOpen: true))
            }
        }
        return items
    }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let workflow = reference.split(separator: "/").last.flatMap({ Int($0.split(separator: "@").first ?? "") }) else { return nil }
        let branch = try await resolvedBranch()
        let found = try await api.get("repos/\(api.repository)/actions/workflows/\(workflow)/runs", query: [
            URLQueryItem(name: "branch", value: branch), URLQueryItem(name: "status", value: "completed"),
            URLQueryItem(name: "per_page", value: "1"),
        ])
        guard let run = ((found as? [String: Any])?["workflow_runs"] as? [[String: Any]])?.first else { return nil }
        let failed = Self.failures.contains(run["conclusion"] as? String ?? "")
        return try await item(run, workflow: workflow, branch: branch, isOpen: failed, withJobs: failed)
    }

    static func reference(repository: String, workflow: Int, branch: String) -> String {
        "\(repository)@\(branch)/ci/\(workflow)"
    }

    private func resolvedBranch() async throws -> String {
        if !branch.isEmpty { return branch }
        let repository = try await api.get("repos/\(api.repository)") as? [String: Any]
        return repository?["default_branch"] as? String ?? "main"
    }

    private func item(_ run: [String: Any], workflow: Int, branch: String, isOpen: Bool, withJobs: Bool = true) async throws -> SourceItem {
        let name = run["name"] as? String ?? "Workflow \(workflow)"
        let url = run["html_url"] as? String ?? ""
        var details = "The \(name) workflow failed on \(branch)."
        if let commit = run["head_commit"] as? [String: Any], let message = commit["message"] as? String {
            let sha = String((run["head_sha"] as? String ?? "").prefix(7))
            details += "\nCommit \(sha): \(message.split(separator: "\n").first ?? "")"
        }
        if withJobs, let id = run["id"] as? Int {
            let jobs = (try await api.get("repos/\(api.repository)/actions/runs/\(id)/jobs", query: [URLQueryItem(name: "per_page", value: "100")]) as? [String: Any])?["jobs"] as? [[String: Any]] ?? []
            let failed = jobs.filter { Self.failures.contains($0["conclusion"] as? String ?? "") }
            if !failed.isEmpty {
                details += "\n\nFailed:"
                for job in failed {
                    let steps = (job["steps"] as? [[String: Any]] ?? []).filter { Self.failures.contains($0["conclusion"] as? String ?? "") }.compactMap { $0["name"] as? String }
                    details += "\n- \(job["name"] as? String ?? "job")" + (steps.isEmpty ? "" : ": " + steps.joined(separator: ", "))
                }
            }
        }
        details += "\n\nFind why it fails and fix it.\nRun: \(url)"
        return SourceItem(reference: Self.reference(repository: api.repository, workflow: workflow, branch: branch),
                          title: "CI failed: \(name) on \(branch)", details: details, url: url, isOpen: isOpen)
    }
}
