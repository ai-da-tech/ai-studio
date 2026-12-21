import Foundation

/// A display-only summary. Merge authorization always uses the separately verified diff revision.
public enum ReviewReport {
    /// Only immediate merges in a guided delivery require a positive check on the reviewed commit.
    public static func verified(_ state: JSONValue, gitLab: Bool, sha: String) -> Bool {
        guard sha.count == 40, sha.allSatisfy(\.isHexDigit) else { return false }
        if gitLab {
            return state["sha"]?.stringValue == sha && state["state"]?.stringValue == "opened"
                && state["has_conflicts"] == .bool(false) && state["detailed_merge_status"]?.stringValue == "mergeable"
                && state["pipeline"]?["status"]?.stringValue == "success"
                && state["approvals"]?["approvals_left"]?.intValue == 0
        }
        let commit = state["commits"]?["nodes"]?.arrayValue?.last?["commit"]
        return state["headRefOid"]?.stringValue == sha && state["state"]?.stringValue == "OPEN"
            && state["mergeable"]?.stringValue == "MERGEABLE" && state["mergeStateStatus"]?.stringValue == "CLEAN"
            && commit?["statusCheckRollup"]?["state"]?.stringValue == "SUCCESS"
            && !["REVIEW_REQUIRED", "CHANGES_REQUESTED"].contains(state["reviewDecision"]?.stringValue ?? "")
    }

    public struct Run: Identifiable, Sendable {
        public let id: Int
        public let label: String
        public let failed: Bool
        public let active: Bool
    }

    public static func runs(_ value: JSONValue) -> [Run] {
        let rows = value["workflow_runs"]?.arrayValue ?? [value]
        return rows.compactMap { row in
            guard let id = row["id"]?.intValue, id > 0 else { return nil }
            let state = row["conclusion"]?.stringValue ?? row["status"]?.stringValue ?? ""
            let label = [row["name"]?.stringValue, "#\(id)", state].compactMap { $0 }.joined(separator: " · ")
            return Run(id: id, label: label, failed: ["failed", "failure", "timed_out"].contains(state),
                       active: ["queued", "in_progress", "pending", "running", "waiting", "created", "preparing"].contains(state))
        }
    }

    public static func summary(_ value: JSONValue) -> String {
        let commit = value["commits"]?["nodes"]?.arrayValue?.last?["commit"]
        let ci = value["pipeline"]?["status"]?.stringValue ?? commit?["statusCheckRollup"]?["state"]?.stringValue
        return [value["state"]?.stringValue, value["mergeable"]?.stringValue, value["mergeStateStatus"]?.stringValue,
                value["detailed_merge_status"]?.stringValue, value["reviewDecision"]?.stringValue,
                ci.map { "CI " + $0 }].compactMap { $0 }.joined(separator: " · ")
    }

    public static func annotatedDiff(_ diff: String, threads: JSONValue) -> String {
        let nodes = threads["reviewThreads"]?["nodes"]?.arrayValue ?? threads["threads"]?.arrayValue ?? []
        var notes: [String: [Int: [String]]] = [:]
        for node in nodes {
            guard let file = node["path"]?.stringValue, let line = node["line"]?.intValue else { continue }
            let comments = node["comments"]?["nodes"]?.arrayValue ?? node["comments"]?.arrayValue ?? []
            let mark = node["isResolved"] == .bool(true) ? "✓" : "○"
            for comment in comments {
                guard let body = comment["body"]?.stringValue else { continue }
                let author = comment["author"]?["login"]?.stringValue ?? comment["author"]?["username"]?.stringValue ?? "?"
                let text = body.replacingOccurrences(of: "\n", with: "\n    │ ")
                notes[file, default: [:]][line, default: []].append("    │ \(mark) @\(author)  \(text)")
            }
        }
        guard !notes.isEmpty else { return diff }
        var file = "", line: Int?
        var output: [String] = []
        for raw in diff.components(separatedBy: "\n") {
            output.append(raw)
            if raw.hasPrefix("diff --git ") { file = ""; line = nil }
            else if raw.hasPrefix("+++ b/") && line == nil { file = String(raw.dropFirst(6)) }
            else if raw.hasPrefix("@@ ") {
                let range = raw.split(separator: " ").dropFirst(2).first
                line = range.flatMap { Int($0.dropFirst().prefix(while: \.isNumber)) }
            } else if raw.hasPrefix("+") || raw.hasPrefix(" ") {
                if let current = line {
                    output += notes[file]?[current] ?? []
                    line = current + 1
                }
            } else if !raw.hasPrefix("-") && !raw.hasPrefix("\\") {
                file = raw
                line = nil
            }
        }
        return output.joined(separator: "\n")
    }
}
