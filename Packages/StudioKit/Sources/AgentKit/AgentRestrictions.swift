import Foundation

/// Additional limits on tools mediated by Studio. They cannot grant a tool or override Plan.
public enum AgentAction: String, Sendable, CaseIterable {
    case delegation, review, merge, pipeline, release, tracker, infrastructure, commands, edits, external

    public enum Rule: String, Sendable, CaseIterable { case inherit, ask, deny }

    public func key(_ handle: String, project: UUID? = nil, environment: String? = nil) -> String {
        let suffix = environment.map { ".environment." + $0 } ?? ""
        return "AgentAction.\(project?.uuidString ?? "shared").\(handle).\(rawValue)" + suffix
    }

    public static func category(_ spec: ToolSpec) -> Self? {
        guard spec.risk != .read else { return nil }
        let name = spec.name.lowercased()
        if ["github_", "gitlab_"].contains(where: name.contains) {
            if ["merge_pull_request", "merge_merge_request", "enable_auto_merge"].contains(where: name.hasSuffix) { return .merge }
            if ["retry_failed_jobs", "cancel_pipeline"].contains(where: name.hasSuffix) { return .pipeline }
            if ["create_tag", "create_release"].contains(where: name.hasSuffix) { return .release }
        }
        if ["create_task", "hand_off_task", "set_status"].contains(name) { return .delegation }
        if name.contains("approve_merge_request") || name.contains("approve_pull_request") { return .review }
        if ["jira_", "youtrack_", "linear_", "redmine_", "openproject_"].contains(where: name.contains) || name == "finish_task" { return .tracker }
        if ["kube_", "k8s_", "kubernetes_", "docker_", "deploy_", "helm_"].contains(where: name.contains) { return .infrastructure }
        if name == "shell" || name.hasSuffix(".execute") { return .commands }
        return spec.risk == .write ? .edits : .external
    }

    public static func restriction(for spec: ToolSpec, handle: String, project: UUID?, environment: String? = nil, defaults: UserDefaults = .standard) -> Rule {
        guard let action = category(spec) else { return .inherit }
        let categories: [Self] = [.merge, .pipeline, .release].contains(action) ? [action, spec.risk == .write ? .edits : .external] : [action]
        func rule(_ id: UUID?, _ environment: String? = nil) -> Rule {
            let values = categories.compactMap { category in
                defaults.string(forKey: category.key(handle, project: id, environment: environment)).flatMap(Rule.init(rawValue:))
            }
            return values.contains(.deny) ? .deny : values.contains(.ask) ? .ask : .inherit
        }
        var rules = [rule(nil)]
        if let project { rules.append(rule(project)) }
        if let environment {
            rules.append(rule(nil, environment))
            if let project { rules.append(rule(project, environment)) }
        }
        if rules.contains(.deny) { return .deny }
        if action == .merge || spec.name == "docker_engine_start" || spec.name == "schedule_server_job" || rules.contains(.ask) { return .ask }
        return .inherit
    }
}
