import Foundation

/// Which contexts each of a project's Kubernetes servers shows on its page.
///
/// A server that lists its contexts (`KUBE_CONTEXTS_ALLOWED`) shows those. A server with no list shows its
/// kubeconfig's contexts that don't look like production, but not one another server of the project already shows —
/// by its name, or by its API server: two servers reading one `~/.kube/config` showed the same preprod cluster twice,
/// once under an old second context name (the user, 2026-12-15: «добавил один кубернетис — вылезло два»).
public enum KubeClusterChoice {
    public struct Server: Sendable {
        /// The contexts it allows; any but production ones when empty.
        public let allowed: [String]
        /// Its kubeconfig's contexts.
        public let contexts: [KubeContext]

        public init(allowed: [String], contexts: [KubeContext]) {
            self.allowed = allowed
            self.contexts = contexts
        }
    }

    /// The contexts each server shows, in the servers' order; a context goes to the first server that shows it.
    public static func choose(_ servers: [Server]) -> [[KubeContext]] {
        // What the servers with a list show is theirs, wherever they stand in the order.
        var listed: [(server: Int, name: String, endpoint: String)] = []
        for (index, server) in servers.enumerated() {
            for name in server.allowed {
                if let context = server.contexts.first(where: { $0.name == name }) { listed.append((index, name, endpoint(context.server))) }
            }
        }
        var shown: [(server: Int, name: String, endpoint: String)] = []
        var chosen: [[KubeContext]] = []
        for (index, server) in servers.enumerated() {
            var own: [KubeContext] = []
            if server.allowed.isEmpty {
                for context in server.contexts where !context.looksLikeProduction {
                    let address = endpoint(context.server)
                    let elsewhere = (listed + shown).contains { $0.server != index && ($0.name == context.name || $0.endpoint == address) }
                    // One API server under two contexts is one cluster: an old context name left in the file
                    // showed it twice (the user, 2026-12-15). Listed by name, both stay: the user asked for them.
                    if elsewhere || own.contains(where: { $0.name == context.name || endpoint($0.server) == address }) { continue }
                    own.append(context)
                }
            } else {
                for name in server.allowed {
                    guard let context = server.contexts.first(where: { $0.name == name }),
                          !shown.contains(where: { $0.name == name }), !own.contains(where: { $0.name == name }) else { continue }
                    own.append(context)
                }
            }
            shown += own.map { (index, $0.name, endpoint($0.server)) }
            chosen.append(own)
        }
        return chosen
    }

    /// The API server as one address, whatever case, default port or trailing slash the kubeconfig wrote it with.
    static func endpoint(_ url: URL) -> String {
        let scheme = (url.scheme ?? "https").lowercased()
        let port = url.port ?? (scheme == "http" ? 80 : 443)
        var path = url.path(percentEncoded: false)
        while path.hasSuffix("/") { path.removeLast() }
        return "\(scheme)://\((url.host() ?? "").lowercased()):\(port)\(path)"
    }
}
