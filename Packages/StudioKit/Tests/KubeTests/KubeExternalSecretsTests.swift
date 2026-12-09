import Databases
import Foundation
import Testing
@testable import Kube

/// Objects as External Secrets Operator v2.15 keeps them on the test k3s (scripts/test-kubernetes/external-secrets.sh).
private let failing = JSONNode.parse(#"""
{"apiVersion":"external-secrets.io/v1","kind":"ExternalSecret",
 "metadata":{"name":"mail","namespace":"shop","annotations":{"force-sync":"1796835000"}},
 "spec":{"refreshInterval":"1h","secretStoreRef":{"kind":"SecretStore","name":"vault"},"target":{"name":"mail"},
         "data":[{"remoteRef":{"key":"shop/production/mail","property":"password"},"secretKey":"password"}]},
 "status":{"binding":{"name":""},"conditions":[{"lastTransitionTime":"2026-12-09T16:49:38Z","message":"could not get secret data from provider",
           "reason":"SecretSyncedError","status":"False","type":"Ready"}],"refreshTime":null}}
"""#)!

private let synced = JSONNode.parse(#"""
{"metadata":{"name":"stripe","namespace":"shop"},
 "spec":{"refreshInterval":"0","secretStoreRef":{"kind":"ClusterSecretStore","name":"vault-platform"},"target":{"name":"stripe","creationPolicy":"Merge"},
         "dataFrom":[{"extract":{"key":"shop/production/stripe"}},{"find":{"path":"shop/production","name":{"regexp":"^api"}}}]},
 "status":{"conditions":[{"type":"Ready","status":"True","reason":"SecretSynced","message":"secret synced"}],"refreshTime":"2026-12-09T16:49:38Z"}}
"""#)!

private let store = JSONNode.parse(#"""
{"metadata":{"name":"vault","namespace":"shop"},
 "spec":{"provider":{"vault":{"server":"http://172.17.0.1:18200","path":"secret","version":"v2",
                              "auth":{"kubernetes":{"mountPath":"k8s-shop","role":"shop-reader"}}}}},
 "status":{"conditions":[{"type":"Ready","status":"True","reason":"Valid","message":"store validated"}]}}
"""#)!

@Test func anExternalSecretSaysWhatItReadsAndHowItWent() throws {
    let secret = try #require(KubeExternalSecret(failing))
    #expect(secret.storeName == "vault" && secret.storeKind == "SecretStore" && secret.target == "mail")
    #expect(secret.entries == [.init(secretKey: "password", key: "shop/production/mail", property: "password", version: nil, isSearch: false)])
    #expect(secret.ready == false && secret.reason == "SecretSyncedError" && secret.refreshTime == nil && secret.forceSync == "1796835000")

    let other = try #require(KubeExternalSecret(synced))
    #expect(other.ready == true && other.creationPolicy == "Merge" && other.storeKindID == KubeSecretStore.clusterKindID)
    #expect(other.entries.map(\.key) == ["shop/production/stripe", "shop/production/^api"])
    #expect(other.entries.map(\.isSearch) == [false, true])
}

@Test func externalSecretDetailsLinkTheStoreAndTheSecret() throws {
    let kind = KubeKind.externalSecrets
    let sections = kind.details(of: failing)
    guard case .fields(_, let sync)? = sections.first(where: { $0.id == "Sync" }) else { Issue.record("no Sync section"); return }
    #expect(sync.first { $0.key == "Status" }?.tone == .failure)
    #expect(sync.first { $0.key == "SecretStore" }?.link == KubeLink(kind: KubeSecretStore.kindID, name: "vault", namespace: "shop"))
    #expect(sync.first { $0.key == "Target Secret" }?.link == KubeLink(kind: "secrets", name: "mail", namespace: "shop"))
    guard case .fields(_, let keys)? = sections.first(where: { $0.id == "Remote Keys" }) else { Issue.record("no keys"); return }
    #expect(keys.map(\.value) == ["shop/production/mail#password"])
}

@Test func aVaultStoreNamesItsServerMountAndSignIn() throws {
    let found = try #require(KubeSecretStore(store))
    #expect(found.provider == "vault" && found.ready == true)
    let vault = try #require(found.vault)
    #expect(vault.server == "http://172.17.0.1:18200" && vault.version == "v2")
    #expect(vault.auth == "kubernetes (k8s-shop, role shop-reader)")
    #expect(vault.fullPath("shop/production/mail") == "secret/shop/production/mail")
    #expect(vault.fullPath("secret/shop/x") == "secret/shop/x")
}

@Test func aSyncedSecretIsControlledByItsExternalSecret() {
    let secret = JSONNode.parse(#"{"metadata":{"name":"postgres-credentials","namespace":"shop","ownerReferences":[{"apiVersion":"external-secrets.io/v1","controller":true,"kind":"ExternalSecret","name":"postgres"}]}}"#)!
    #expect(KubeKind.ownerCell(secret).link == KubeLink(kind: KubeExternalSecret.kindID, name: "postgres", namespace: "shop"))
}

@Test func theOperatorsLogSaysWhyASyncFailed() {
    let log = #"""
    {"level":"info","ts":1796835000.1,"msg":"reconciled secret","ExternalSecret":{"name":"postgres","namespace":"shop"}}
    {"level":"error","ts":1796835039.5901291,"msg":"Reconciler error","controller":"externalsecret","ExternalSecret":{"name":"mail","namespace":"shop"},"namespace":"shop","name":"mail","error":"error processing spec.data[0] (key: shop/production/mail), err: Secret does not exist","stacktrace":"x"}
    {"level":"error","ts":1796835039.6,"msg":"Reconciler error","ExternalSecret":{"name":"mail","namespace":"other"},"namespace":"other","name":"mail","error":"elsewhere"}
    """#
    #expect(KubeClient.lastError(in: log, name: "mail", namespace: "shop") == "error processing spec.data[0] (key: shop/production/mail), err: Secret does not exist")
    #expect(KubeClient.lastError(in: log, name: "postgres", namespace: "shop") == nil)
}

/// Against the test k3s with External Secrets Operator (scripts/test-kubernetes/external-secrets.sh): the store is
/// read, a sync is asked for, and the operator's log says why `mail` doesn't sync.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ESO_LIVE"] != nil))
func externalSecretsOnTheTestCluster() async throws {
    let path = NSString(string: "~/.ai-studio/test-k3s/kubeconfig").expandingTildeInPath
    let client = try KubeClient(try #require(try await KubeConfig.load(path: path).contexts.first { $0.name == "ai-studio-test" }))
    let postgres = try #require(KubeExternalSecret(try await client.get(KubeKind.externalSecrets.path(of: "postgres", namespace: "shop"))))
    #expect(postgres.ready == true)
    let store = try #require(try await client.secretStore(of: postgres))
    #expect(store.vault?.path == "secret" && store.vault?.auth == "token (Secret vault-token)")
    let now = Date.now
    try await client.forceSync("postgres", namespace: "shop", at: now)
    let after = try #require(KubeExternalSecret(try await client.get(KubeKind.externalSecrets.path(of: "postgres", namespace: "shop"))))
    #expect(after.forceSync == String(Int(now.timeIntervalSince1970)))
    let error = await client.externalSecretError("mail", namespace: "shop")
    #expect(error?.contains("Secret does not exist") == true)
}
