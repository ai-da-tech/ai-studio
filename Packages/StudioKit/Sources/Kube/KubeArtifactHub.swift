import Databases
import Foundation

/// A Helm chart as Artifact Hub lists it.
public struct KubeChartPackage: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let appVersion: String
    public let description: String
    public let repository: String
    public let repositoryTitle: String
    /// Where helm gets it: a chart repository's address, or `oci://…`.
    public let repositoryURL: String
    public let official: Bool
    public let verified: Bool
    public let stars: Int
    public let deprecated: Bool

    /// What helm is given: the chart's name with `--repo`, or the whole reference of an OCI registry's.
    public var chart: (reference: String, repo: String?) {
        if repositoryURL.hasPrefix("oci://") {
            let base = repositoryURL.hasSuffix("/") ? String(repositoryURL.dropLast()) : repositoryURL
            return (base.hasSuffix("/\(name)") ? base : "\(base)/\(name)", nil)
        }
        return (name, repositoryURL)
    }

    init?(_ node: JSONNode) {
        guard let id = node["package_id"]?.string, let name = node["name"]?.string, let repository = node["repository"],
              let url = repository["url"]?.string else { return nil }
        self.id = id
        self.name = name
        version = node["version"]?.string ?? ""
        appVersion = node["app_version"]?.string ?? ""
        description = node["description"]?.string ?? ""
        self.repository = repository["name"]?.string ?? ""
        repositoryTitle = repository["display_name"]?.string ?? repository["name"]?.string ?? ""
        repositoryURL = url
        official = repository["official"] == .bool(true)
        verified = repository["verified_publisher"] == .bool(true)
        stars = node["stars"]?.int ?? 0
        deprecated = node["deprecated"] == .bool(true)
    }
}

/// Artifact Hub (artifacthub.io), where Helm charts are found, as the kuberneties extension searches it: only what
/// the user types is sent.
public enum KubeArtifactHub {
    static let base = URL(string: "https://artifacthub.io/api/v1/")!

    /// Helm charts for a query, the most relevant first.
    public static func search(_ query: String) async throws -> [KubeChartPackage] {
        var components = URLComponents(url: base.appending(path: "packages/search"), resolvingAgainstBaseURL: false)!
        components.queryItems = [.init(name: "kind", value: "0"), .init(name: "limit", value: "25"),
                                 .init(name: "sort", value: "relevance"), .init(name: "ts_query_web", value: query)]
        let node = try await json(components.url!)
        return node["packages"]?.items.compactMap(KubeChartPackage.init) ?? []
    }

    /// A chart's versions that aren't prereleases, newest first, at most 30.
    public static func versions(of package: KubeChartPackage) async throws -> [String] {
        let url = base.appending(path: "packages/helm/\(package.repository)/\(package.name)")
        let node = try await json(url)
        let versions = (node["available_versions"]?.items ?? [])
            .filter { $0["prerelease"] != .bool(true) }
            .sorted { ($0["ts"]?.int ?? 0) > ($1["ts"]?.int ?? 0) }
            .compactMap { $0["version"]?.string }
        return versions.isEmpty ? [package.version] : Array(versions.prefix(30))
    }

    /// The chart's default values at a version, as the chart's values.yaml has them.
    public static func values(of package: KubeChartPackage, version: String) async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: request(base.appending(path: "packages/\(package.id)/\(version)/values")))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return "# The chart publishes no default values.\n" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A release's name as Helm takes it: lowercase letters, digits and dashes, at most 53.
    public static func isReleaseName(_ name: String) -> Bool {
        name.count <= 53 && name.wholeMatch(of: /[a-z0-9]([-a-z0-9]*[a-z0-9])?/) != nil
    }

    private static func json(_ url: URL) async throws -> JSONNode {
        let (data, response) = try await URLSession.shared.data(for: request(url))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let node = JSONNode.parse(String(decoding: data, as: UTF8.self)) else {
            throw KubeClient.Failure(message: String(localized: "Artifact Hub answered \(status)."), status: status)
        }
        return node
    }

    private static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("AI Studio", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

extension KubeHelmCommand {
    /// `helm upgrade --install` of a chart from a repository or registry as a new release, its namespace made
    /// when missing. `dryRun` asks the server and keeps nothing, the release as JSON, Secrets hidden.
    public static func install(release: String, namespace: String, package: KubeChartPackage, version: String,
                               valuesFile: String, dryRun: Bool) -> [String] {
        let chart = package.chart
        var arguments = ["upgrade", "--install", release, chart.reference]
        if let repo = chart.repo { arguments += ["--repo", repo] }
        arguments += ["--version", version, "--namespace", namespace, "--create-namespace", "--values", valuesFile]
        arguments += dryRun ? ["--dry-run=server", "--hide-secret", "--output", "json"] : ["--wait", "--timeout", "10m"]
        return arguments
    }
}
