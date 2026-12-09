import Databases
import Foundation

/// An ExternalSecret of External Secrets Operator: where its values come from (a SecretStore or ClusterSecretStore and
/// the keys read there), the Secret it writes, and how its last sync went.
public struct KubeExternalSecret: Sendable, Equatable {
    /// One thing read from the store: a key's property put under `secretKey`, or (dataFrom) every property of a key or
    /// of the keys a search finds.
    public struct Entry: Sendable, Equatable, Identifiable {
        /// The Secret's key it fills; nil when every property of the remote key becomes one.
        public let secretKey: String?
        /// The remote key: in Vault, the secret's path under the store's mount.
        public let key: String
        public let property: String?
        public let version: String?
        /// dataFrom.find: a path prefix or a name pattern rather than one key.
        public let isSearch: Bool
        public var id: String { (secretKey ?? "*") + "\u{1}" + key + "\u{1}" + (property ?? "") }
    }

    public static let kindID = "externalsecrets.external-secrets.io"

    public let name: String
    public let namespace: String
    public let storeName: String
    /// SecretStore or ClusterSecretStore.
    public let storeKind: String
    public let target: String
    public let creationPolicy: String
    public let refreshInterval: String
    public let entries: [Entry]
    /// The Ready condition: nil before the operator has looked at it.
    public let ready: Bool?
    public let reason: String
    public let message: String
    public let refreshTime: String?
    public let forceSync: String?

    public init?(_ object: JSONNode) {
        guard let name = object.at("metadata", "name")?.string else { return nil }
        self.name = name
        namespace = object.at("metadata", "namespace")?.string ?? ""
        let spec = object["spec"]
        storeName = spec?.at("secretStoreRef", "name")?.string ?? ""
        storeKind = spec?.at("secretStoreRef", "kind")?.string ?? "SecretStore"
        target = spec?.at("target", "name")?.string ?? name
        creationPolicy = spec?.at("target", "creationPolicy")?.string ?? "Owner"
        refreshInterval = spec?["refreshInterval"]?.string ?? "1h"
        var entries: [Entry] = []
        for item in spec?["data"]?.items ?? [] {
            guard let key = item.at("remoteRef", "key")?.string else { continue }
            entries.append(Entry(secretKey: item["secretKey"]?.string, key: key, property: item.at("remoteRef", "property")?.string,
                                 version: item.at("remoteRef", "version")?.string, isSearch: false))
        }
        for item in spec?["dataFrom"]?.items ?? [] {
            if let key = item.at("extract", "key")?.string {
                entries.append(Entry(secretKey: nil, key: key, property: item.at("extract", "property")?.string,
                                     version: item.at("extract", "version")?.string, isSearch: false))
            } else if let find = item["find"] {
                let pattern = find.at("name", "regexp")?.string
                let path = find["path"]?.string ?? ""
                entries.append(Entry(secretKey: nil, key: pattern.map { path.isEmpty ? $0 : "\(path)/\($0)" } ?? path, property: nil, version: nil, isSearch: true))
            }
        }
        self.entries = entries
        let condition = (object.at("status", "conditions")?.items ?? []).first { $0["type"]?.string == "Ready" }
        ready = condition?["status"]?.string.map { $0 == "True" }
        reason = condition?["reason"]?.string ?? ""
        message = condition?["message"]?.string ?? ""
        refreshTime = object.at("status", "refreshTime")?.string
        forceSync = object.at("metadata", "annotations", "force-sync")?.string
    }

    /// The store's kind id on the page, for links.
    public var storeKindID: String { storeKind == "ClusterSecretStore" ? KubeSecretStore.clusterKindID : KubeSecretStore.kindID }
}

/// A SecretStore or ClusterSecretStore: which provider it reads, and for Vault the server, mount and sign-in.
public struct KubeSecretStore: Sendable, Equatable {
    public struct Vault: Sendable, Equatable {
        public let server: String
        /// The mount (and maybe a folder under it) keys are read from.
        public let path: String
        /// v1 or v2 of KV.
        public let version: String
        public let namespace: String?
        public let auth: String

        /// The secret's path in Vault as the Vault page lists it: the store's path, then the key.
        public func fullPath(_ key: String) -> String {
            let path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let key = key.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // A key may already carry the mount, as the operator allows with KV 1 paths.
            if path.isEmpty || key.hasPrefix(path + "/") { return key }
            return path + "/" + key
        }
    }

    public static let kindID = "secretstores.external-secrets.io"
    public static let clusterKindID = "clustersecretstores.external-secrets.io"

    public let name: String
    public let namespace: String?
    /// vault, aws, gcpsm, azurekv, kubernetes… as the spec names it.
    public let provider: String
    public let vault: Vault?
    public let ready: Bool?
    public let message: String

    public init?(_ object: JSONNode) {
        guard let name = object.at("metadata", "name")?.string else { return nil }
        self.name = name
        namespace = object.at("metadata", "namespace")?.string
        let providers = object.at("spec", "provider")?.fields ?? []
        provider = providers.first?.key ?? ""
        if let vault = object.at("spec", "provider", "vault"), let server = vault["server"]?.string {
            let auth = vault["auth"]?.fields.first
            var method = auth?.key ?? ""
            switch method {
            case "tokenSecretRef": method = "token (Secret \(auth?.value["name"]?.string ?? ""))"
            case "kubernetes":
                method = "kubernetes (\(auth?.value["mountPath"]?.string ?? "kubernetes"), role \(auth?.value["role"]?.string ?? ""))"
            case "appRole": method = "AppRole (\(auth?.value["path"]?.string ?? "approle"))"
            case "jwt": method = "JWT (\(auth?.value["path"]?.string ?? "jwt"), role \(auth?.value["role"]?.string ?? ""))"
            default: break
            }
            self.vault = Vault(server: server, path: vault["path"]?.string ?? "", version: vault["version"]?.string ?? "v2",
                               namespace: vault["namespace"]?.string, auth: method)
        } else {
            vault = nil
        }
        let condition = (object.at("status", "conditions")?.items ?? []).first { $0["type"]?.string == "Ready" }
        ready = condition?["status"]?.string.map { $0 == "True" }
        message = condition?["message"]?.string ?? ""
    }
}

extension KubeKind {
    /// What an ExternalSecret reads and writes, and what a store reaches, as detail sections.
    func externalSecretsDetails(_ object: JSONNode, now: Date) -> [KubeDetailSection] {
        switch id {
        case KubeExternalSecret.kindID:
            guard let secret = KubeExternalSecret(object) else { return [] }
            let status: (String, KubeTone) = switch secret.ready {
            case true?: (String(localized: "Synced"), .ok)
            case false?: (secret.reason.isEmpty ? String(localized: "Not synced") : secret.reason, .failure)
            case nil: (String(localized: "Waiting for the operator"), .muted)
            }
            var sync = [
                KubeField("Status", status.0, tone: status.1),
                KubeField("Last Sync", secret.refreshTime.map { "\(Self.age($0, now: now)) ago · \($0)" }),
                KubeField("Refresh Interval", secret.refreshInterval == "0" || secret.refreshInterval == "0s" ? String(localized: "never — only when changed") : secret.refreshInterval),
                KubeField(secret.storeKind, secret.storeName, link: KubeLink(kind: secret.storeKindID, name: secret.storeName,
                                                                            namespace: secret.storeKind == "ClusterSecretStore" ? nil : secret.namespace)),
                KubeField("Target Secret", secret.target, link: KubeLink(kind: "secrets", name: secret.target, namespace: secret.namespace)),
                KubeField("Creation Policy", secret.creationPolicy),
            ]
            if secret.ready == false, !secret.message.isEmpty { sync.insert(KubeField("Message", secret.message, tone: .failure), at: 1) }
            return [.fields("Sync", sync), .fields("Remote Keys", secret.entries.map { entry in
                let from = entry.key + (entry.property.map { "#" + $0 } ?? "") + (entry.version.map { " @" + $0 } ?? "")
                return KubeField(entry.secretKey ?? (entry.isSearch ? String(localized: "found under") : String(localized: "all of")), from)
            })]
        case KubeSecretStore.kindID, KubeSecretStore.clusterKindID:
            guard let store = KubeSecretStore(object) else { return [] }
            var fields = [
                KubeField("Status", store.ready == true ? String(localized: "Valid") : store.ready == false ? String(localized: "Invalid") : String(localized: "Waiting for the operator"),
                          tone: store.ready == true ? .ok : store.ready == false ? .failure : .muted),
                KubeField("Provider", store.provider),
            ]
            if store.ready == false, !store.message.isEmpty { fields.append(KubeField("Message", store.message, tone: .failure)) }
            if let vault = store.vault {
                fields += [
                    KubeField("Server", vault.server),
                    KubeField("Path", vault.path),
                    KubeField("KV Version", vault.version),
                    KubeField("Namespace", vault.namespace),
                    KubeField("Signs In With", vault.auth),
                ]
            }
            return [.fields("Provider", fields)]
        default:
            return []
        }
    }
}

extension KubeClient {
    /// Asks the operator to sync the ExternalSecret now rather than at its next refresh, as its docs say: by setting
    /// the `force-sync` annotation to a new value.
    public func forceSync(_ name: String, namespace: String, at date: Date = .now) async throws {
        let patch = #"{"metadata":{"annotations":{"force-sync":"\#(Int(date.timeIntervalSince1970))"}}}"#
        _ = try await change("PATCH", KubeKind.externalSecrets.path(of: name, namespace: namespace), body: Data(patch.utf8),
                             type: "application/merge-patch+json")
    }

    public func secretStore(of secret: KubeExternalSecret) async throws -> KubeSecretStore? {
        let kind = secret.storeKind == "ClusterSecretStore" ? KubeKind.clusterSecretStores : KubeKind.secretStores
        return KubeSecretStore(try await get(kind.path(of: secret.storeName, namespace: secret.storeKind == "ClusterSecretStore" ? nil : secret.namespace)))
    }

    /// The operator's last error about the ExternalSecret, from its controller's log: the Ready condition only says
    /// "could not get secret data from provider", while the log says which key and why. Nil when the log has none or
    /// can't be read.
    public func externalSecretError(_ name: String, namespace: String) async -> String? {
        guard let pods = try? await get("/api/v1/pods", query: ["labelSelector": "app.kubernetes.io/name=external-secrets"]) else { return nil }
        for pod in pods["items"]?.items ?? [] {
            guard let podName = pod.at("metadata", "name")?.string, let podNamespace = pod.at("metadata", "namespace")?.string,
                  let log = try? await text(KubeKind.pods.path(of: podName, namespace: podNamespace) + "/log", query: ["tailLines": "5000", "sinceSeconds": "86400"])
            else { continue }
            if let found = Self.lastError(in: log, name: name, namespace: namespace) { return found }
        }
        return nil
    }

    /// The newest error line of the operator's JSON log about that ExternalSecret.
    static func lastError(in log: String, name: String, namespace: String) -> String? {
        for line in log.split(whereSeparator: \.isNewline).reversed() where line.contains("\"error\"") && line.contains(name) {
            guard let entry = JSONNode.parse(String(line)), entry["level"]?.string == "error",
                  entry.at("ExternalSecret", "name")?.string == name || entry["name"]?.string == name,
                  entry.at("ExternalSecret", "namespace")?.string == namespace || entry["namespace"]?.string == namespace,
                  let error = entry["error"]?.string else { continue }
            return error
        }
        return nil
    }
}

extension KubeKind {
    static let externalSecrets = KubeKind(id: KubeExternalSecret.kindID, title: "ExternalSecret", group: .custom, base: "/apis/external-secrets.io/v1",
                                          plural: "externalsecrets", namespaced: true, symbol: "puzzlepiece.extension", apiGroup: "external-secrets.io")
    static let secretStores = KubeKind(id: KubeSecretStore.kindID, title: "SecretStore", group: .custom, base: "/apis/external-secrets.io/v1",
                                       plural: "secretstores", namespaced: true, symbol: "puzzlepiece.extension", apiGroup: "external-secrets.io")
    static let clusterSecretStores = KubeKind(id: KubeSecretStore.clusterKindID, title: "ClusterSecretStore", group: .custom, base: "/apis/external-secrets.io/v1",
                                              plural: "clustersecretstores", namespaced: false, symbol: "puzzlepiece.extension", apiGroup: "external-secrets.io")
}
