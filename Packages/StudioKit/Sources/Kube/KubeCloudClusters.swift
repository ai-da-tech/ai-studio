import Foundation
import MCPKit

/// Managed clusters, as the user's kuberneties extension connects them: each cloud's own command-line tool lists
/// the clusters of the account it is signed in to and writes a cluster's kubeconfig to a file of AI Studio's, which
/// `KubeConfigImport` merges into the user's. AI Studio never signs in: the tool must be signed in already
/// (`yc init`, `aws configure`, `gcloud auth login`, `az login`), and the kubeconfig it writes runs the same tool to
/// get tokens.
public enum KubeCloudClusters {
    public enum Provider: String, Sendable, CaseIterable, Identifiable {
        case yandex, amazon, google, azure

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .yandex: "Yandex Managed Service for Kubernetes"
            case .amazon: "Amazon EKS"
            case .google: "Google Kubernetes Engine"
            case .azure: "Azure Kubernetes Service"
            }
        }

        public var command: String {
            switch self {
            case .yandex: "yc"
            case .amazon: "aws"
            case .google: "gcloud"
            case .azure: "az"
            }
        }

        /// How the tool is signed in, when listing fails.
        public var signIn: String {
            switch self {
            case .yandex: "yc init"
            case .amazon: "aws configure"
            case .google: "gcloud auth login"
            case .azure: "az login"
            }
        }

        /// The maker's page on installing the tool.
        public var installation: URL {
            switch self {
            case .yandex: URL(string: "https://yandex.cloud/docs/cli/quickstart")!
            case .amazon: URL(string: "https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html")!
            case .google: URL(string: "https://cloud.google.com/sdk/docs/install")!
            case .azure: URL(string: "https://learn.microsoft.com/cli/azure/install-azure-cli-macos")!
            }
        }

        /// What narrows the list, when the tool needs it: AWS's region, Yandex Cloud's folder, Google's project.
        public var scopeTitle: String? {
            switch self {
            case .yandex: String(localized: "Folder ID")
            case .amazon: String(localized: "Region")
            case .google: String(localized: "Project")
            case .azure: nil
            }
        }

        /// The tool: on the tools' PATH, or where its installer puts it.
        public func program() -> URL? {
            KubeCloudClusters.folders.map { URL(filePath: $0).appending(path: command) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
        }
    }

    public struct Cluster: Sendable, Hashable, Identifiable {
        public let provider: Provider
        public let id: String
        public let name: String
        public let location: String?
        public let status: String?
        /// What fetching its credentials needs besides the name: AWS's region, Google's location, Azure's group.
        public let scope: String?
        /// Yandex Cloud: whether the cluster has a public address.
        public let isPublic: Bool

        public init(provider: Provider, id: String, name: String, location: String? = nil, status: String? = nil, scope: String? = nil, isPublic: Bool = true) {
            self.provider = provider
            self.id = id
            self.name = name
            self.location = location
            self.status = status
            self.scope = scope
            self.isPublic = isPublic
        }
    }

    /// The tools' PATH, which has the folders Yandex Cloud's and Google's installers use.
    static var folders: [String] {
        MCPConnection.toolPath.split(separator: ":").map(String.init)
    }

    // MARK: Command lines

    public static func listArguments(_ provider: Provider, scope: String?) -> [String] {
        let scope = scope?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        switch provider {
        case .yandex: return ["managed-kubernetes", "cluster", "list", "--format", "json"] + (scope.map { ["--folder-id", $0] } ?? [])
        case .amazon: return ["eks", "list-clusters", "--output", "json"] + (scope.map { ["--region", $0] } ?? [])
        case .google: return ["container", "clusters", "list", "--format=json"] + (scope.map { ["--project", $0] } ?? [])
        case .azure: return ["aks", "list", "-o", "json"]
        }
    }

    /// The command writing the cluster's kubeconfig into `file`; Google's tool writes where `KUBECONFIG` says.
    public static func credentialArguments(_ cluster: Cluster, file: String, internalAddress: Bool = false, project: String? = nil) -> (arguments: [String], environment: [String: String]) {
        switch cluster.provider {
        case .yandex:
            return (["managed-kubernetes", "cluster", "get-credentials", "--id", cluster.id, internalAddress ? "--internal" : "--external", "--kubeconfig", file, "--force"], [:])
        case .amazon:
            return (["eks", "update-kubeconfig", "--name", cluster.name] + (cluster.scope.map { ["--region", $0] } ?? []) + ["--kubeconfig", file, "--alias", cluster.name], [:])
        case .google:
            let project = project?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            return (["container", "clusters", "get-credentials", cluster.name, "--location", cluster.scope ?? ""] + (project.map { ["--project", $0] } ?? []), ["KUBECONFIG": file])
        case .azure:
            return (["aks", "get-credentials", "--name", cluster.name, "--resource-group", cluster.scope ?? "", "--file", file, "--overwrite-existing"], [:])
        }
    }

    // MARK: Lists

    /// The tool's JSON list of clusters; AWS's names only, in the region asked.
    public static func clusters(_ provider: Provider, from output: String, scope: String? = nil) -> [Cluster] {
        guard let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) else { return [] }
        let list = json as? [[String: Any]] ?? []
        switch provider {
        case .yandex:
            return list.compactMap { entry in
                guard let id = entry["id"] as? String, let name = entry["name"] as? String else { return nil }
                let master = entry["master"] as? [String: Any]
                let zonal = (master?["zonal_master"] as? [String: Any])?["zone_id"] as? String
                let regional = (master?["regional_master"] as? [String: Any])?["region_id"] as? String
                let located = ((master?["locations"] as? [[String: Any]])?.first)?["zone_id"] as? String
                let endpoints = master?["endpoints"] as? [String: Any]
                let isPublic = (endpoints?["external_v4_endpoint"] as? String).map { !$0.isEmpty } ?? false
                return Cluster(provider: provider, id: id, name: name, location: zonal ?? regional ?? located, status: entry["status"] as? String, isPublic: isPublic)
            }
        case .amazon:
            let names = (json as? [String: Any])?["clusters"] as? [String] ?? []
            let region = scope?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            return names.map { Cluster(provider: provider, id: $0, name: $0, location: region, scope: region) }
        case .google:
            return list.compactMap { entry in
                guard let name = entry["name"] as? String else { return nil }
                let location = entry["location"] as? String ?? entry["zone"] as? String
                return Cluster(provider: provider, id: entry["selfLink"] as? String ?? name, name: name, location: location, status: entry["status"] as? String, scope: location)
            }
        case .azure:
            return list.compactMap { entry in
                guard let name = entry["name"] as? String else { return nil }
                let power = (entry["powerState"] as? [String: Any])?["code"] as? String
                return Cluster(provider: provider, id: entry["id"] as? String ?? name, name: name, location: entry["location"] as? String,
                               status: power ?? entry["provisioningState"] as? String, scope: entry["resourceGroup"] as? String)
            }
        }
    }

    /// Yandex Cloud's folders, `yc resource-manager folder list --format json`: id and name.
    public static func folders(from output: String) -> [(id: String, name: String)] {
        let list = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [[String: Any]] ?? []
        return list.compactMap { entry in
            guard let id = entry["id"] as? String, let name = entry["name"] as? String else { return nil }
            return (id, name)
        }
    }

    // MARK: Running

    /// The clusters the tool's account has; a failure says how the tool is signed in.
    public static func list(_ provider: Provider, scope: String?) async throws -> [Cluster] {
        let output = try await run(provider, listArguments(provider, scope: scope), environment: [:])
        return clusters(provider, from: output, scope: scope)
    }

    /// Yandex Cloud's folders the account sees.
    public static func yandexFolders() async throws -> [(id: String, name: String)] {
        folders(from: try await run(.yandex, ["resource-manager", "folder", "list", "--format", "json"], environment: [:]))
    }

    /// The region `aws configure` set, or nil.
    public static func awsRegion() async -> String? {
        (try? await run(.amazon, ["configure", "get", "region"], environment: [:]))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// The cluster's kubeconfig as the tool writes it.
    public static func kubeconfig(_ cluster: Cluster, internalAddress: Bool = false, project: String? = nil) async throws -> String {
        let fileManager = FileManager.default
        let work = fileManager.temporaryDirectory.appending(path: "ai-studio-cloud-\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: work) }
        let file = work.appending(path: "kubeconfig").path(percentEncoded: false)
        let (arguments, environment) = credentialArguments(cluster, file: file, internalAddress: internalAddress, project: project)
        _ = try await run(cluster.provider, arguments, environment: environment)
        return try String(contentsOfFile: file, encoding: .utf8)
    }

    static func run(_ provider: Provider, _ arguments: [String], environment extra: [String: String]) async throws -> String {
        guard let program = provider.program() else {
            throw KubeConfig.Failure(message: String(localized: "\(provider.command) isn’t installed."))
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = MCPConnection.toolPath
        environment.merge(extra) { $1 }
        do {
            return try await KubeLocalClusters.run(program, arguments, environment: environment, line: nil)
        } catch let failure as KubeConfig.Failure {
            throw KubeConfig.Failure(message: failure.message + "\n" + String(localized: "If \(provider.command) isn’t signed in, run \(provider.signIn) in Terminal."))
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
