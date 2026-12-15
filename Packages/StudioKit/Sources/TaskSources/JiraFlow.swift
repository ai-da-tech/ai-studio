import Foundation
import Store

/// Sprints and the flow between teams in Jira: the open sprints a team's issues are in, and how issues pass
/// from one team's statuses to the next — what waits where and since when.
extension JiraTeam {
    /// The field Jira Software keeps sprints in: a custom field, its id differs between sites.
    func sprintField() async throws -> String? {
        let fields = try await client.get("rest/api/3/field") as? [[String: Any]] ?? []
        return fields.first { ($0["schema"] as? [String: Any])?["custom"] as? String == "com.pyxis.greenhopper.jira:gh-sprint" }?["id"] as? String
    }

    public func sprints(of team: PeopleTeam) async throws -> [TeamSprint] {
        guard let whose = TeamBoard.whose(team), let field = try await sprintField() else { return [] }
        var found: [(TeamIssue, [[String: Any]])] = []
        var token: String?
        repeat {
            var query = [URLQueryItem(name: "jql", value: "\(whose) AND sprint in openSprints() ORDER BY updated DESC"),
                         URLQueryItem(name: "fields", value: Self.fields + "," + field), URLQueryItem(name: "maxResults", value: "100")]
            if let token { query.append(URLQueryItem(name: "nextPageToken", value: token)) }
            let page = try await client.get("rest/api/3/search/jql", query: query) as? [String: Any]
            for raw in page?["issues"] as? [[String: Any]] ?? [] {
                guard let issue = issue(raw) else { continue }
                found.append((issue, (raw["fields"] as? [String: Any])?[field] as? [[String: Any]] ?? []))
            }
            token = page?["isLast"] as? Bool == true ? nil : page?["nextPageToken"] as? String
        } while token != nil && found.count < 1000
        return TeamSprints.sprints(found)
    }

    public func flow(_ teams: [PeopleTeam]) async throws -> TeamFlowReading {
        guard let jql = TeamFlow.query(teams) else { return TeamFlowReading(stages: [], days: TeamFlow.days) }
        var found: [(issue: TeamIssue, changes: [StatusChange], created: Date?)] = []
        var token: String?
        repeat {
            var query = [URLQueryItem(name: "jql", value: jql), URLQueryItem(name: "fields", value: Self.fields + ",created"),
                         URLQueryItem(name: "expand", value: "changelog"), URLQueryItem(name: "maxResults", value: "100")]
            if let token { query.append(URLQueryItem(name: "nextPageToken", value: token)) }
            let page = try await client.get("rest/api/3/search/jql", query: query) as? [String: Any]
            for raw in page?["issues"] as? [[String: Any]] ?? [] {
                guard let issue = issue(raw) else { continue }
                let created = ((raw["fields"] as? [String: Any])?["created"] as? String).flatMap(Self.date)
                found.append((issue, Self.statusChanges(raw), created))
            }
            token = page?["isLast"] as? Bool == true ? nil : page?["nextPageToken"] as? String
        } while token != nil && found.count < 1000
        var left: [UUID: Int] = [:]
        for team in TeamFlow.stages(teams) {
            guard let jql = TeamFlow.leftQuery(team, of: teams) else { continue }
            // What it passed on: counted, not read; a site without the count just doesn't say it.
            if let answer = try? await client.post("rest/api/3/search/approximate-count", body: ["jql": jql]) as? [String: Any],
               let count = answer["count"] as? Int {
                left[team.id] = count
            }
        }
        return TeamFlow.reading(found, teams: teams, left: left)
    }

    static func statusChanges(_ issue: [String: Any]) -> [StatusChange] {
        let histories = (issue["changelog"] as? [String: Any])?["histories"] as? [[String: Any]] ?? []
        return histories.flatMap { history -> [StatusChange] in
            guard let date = (history["created"] as? String).flatMap(Self.date) else { return [] }
            return (history["items"] as? [[String: Any]] ?? []).compactMap { item in
                guard item["field"] as? String == "status", let to = item["toString"] as? String else { return nil }
                return StatusChange(date: date, from: item["fromString"] as? String ?? "", to: to)
            }
        }
    }

    public func statuses(in projects: [String]) async throws -> [String] {
        var names: [String] = []
        if projects.isEmpty {
            names = (try await client.get("rest/api/3/status") as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        } else {
            for key in projects {
                let types = try await client.get("rest/api/3/project/\(key)/statuses") as? [[String: Any]] ?? []
                names += types.flatMap { ($0["statuses"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String } }
            }
        }
        return TeamFlow.unique(names).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
