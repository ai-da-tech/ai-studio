import Databases
import Foundation
import Kube
import MCP
@testable import StudioServers
import Testing

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

private func json(_ result: CallTool.Result) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text(result).utf8)) as? [String: Any])
}

private let kubeconfig = #"""
{"kind":"Config","current-context":"prod",
 "clusters":[{"name":"c-test","cluster":{"server":"https://10.0.0.1:6443"}},{"name":"c-prod","cluster":{"server":"https://10.0.0.2:6443"}}],
 "users":[{"name":"u","user":{"token":"t0k"}}],
 "contexts":[{"name":"test","context":{"cluster":"c-test","user":"u"}},
             {"name":"dev","context":{"cluster":"c-test","user":"u","namespace":"shop"}},
             {"name":"prod","context":{"cluster":"c-prod","user":"u"}}]}
"""#

/// Noon, 2026-12-17: the stub cluster's "now".
private let noon = Date(timeIntervalSince1970: 1_797_508_800)

private func at(_ minutesAgo: Double) -> String { ToolPeriod.iso(noon.addingTimeInterval(-minutesAgo * 60)) }

/// An API server answering by path — JSON for lists and objects, text for logs — that keeps what was asked, and of
/// which context.
private final class Stub: @unchecked Sendable {
    let lock = NSLock()
    var requests: [(context: String, path: String, query: [String: String])] = []
    var answers: [String: String]
    var logs: [String: String]

    init(_ answers: [String: String], logs: [String: String] = [:]) {
        self.answers = answers
        self.logs = logs
    }

    func api(_ context: KubeContext) -> KubeTools.API {
        KubeTools.API(json: { path, query in
            self.lock.withLock { self.requests.append((context.name, path, query)) }
            guard let body = self.answers[path] ?? (path.hasPrefix("/apis/metrics") ? nil : path.hasSuffix("s") ? #"{"items":[]}"# : nil),
                  let node = JSONNode.parse(body) else {
                throw KubeClient.Failure(message: "the server could not find the requested resource", status: 404)
            }
            return node
        }, text: { path, query in
            self.lock.withLock { self.requests.append((context.name, path, query)) }
            guard let log = self.logs[path] else { throw KubeClient.Failure(message: "container not found", status: 400) }
            return log
        })
    }

    func asked(_ path: String) -> [[String: String]] {
        lock.withLock { requests.filter { $0.path == path }.map(\.query) }
    }

    var contexts: Set<String> { lock.withLock { Set(requests.map(\.context)) } }
}

private func tools(_ stub: Stub, _ settings: KubeTools.Settings = .init()) -> KubeTools {
    let (contexts, current) = (try? KubeConfig.parse(Data(kubeconfig.utf8))) ?? ([], nil)
    return KubeTools(settings: settings, contexts: contexts, current: current, now: noon) { stub.api($0) }
}

// MARK: - Contexts and namespaces

@Test func settingsAreReadFromTheEnvironment() {
    let settings = KubeTools.Settings.from(environment: ["KUBECONFIG": " ~/a:~/b ", "KUBE_CONTEXT": "dev", "KUBE_CONTEXTS_ALLOWED": "test, dev",
                                                         "KUBE_NAMESPACES_FILTER": "shop,billing", "READ_ONLY_MODE": "false"])
    #expect(settings == KubeTools.Settings(kubeconfig: "~/a:~/b", defaultContext: "dev", allowedContexts: ["test", "dev"], namespaces: ["shop", "billing"]))
    #expect(KubeTools.Settings.from(environment: [:]) == KubeTools.Settings())
}

@Test func contextsOutsideTheAllowListAreRefused() async throws {
    let stub = Stub([:])
    let kube = tools(stub, .init(allowedContexts: ["test", "dev"]))
    // The kubeconfig's current context (prod) isn't allowed: the first allowed one is the default.
    let listed = try json(await kube.call("kube_contexts", [:]))
    let names = (listed["contexts"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
    #expect(names == ["test", "dev"])
    #expect((listed["contexts"] as? [[String: Any]])?.first?["default"] as? Bool == true)
    #expect((listed["not_allowed"] as? String)?.hasPrefix("1 more") == true)
    #expect(!text(await kube.call("kube_contexts", [:])).contains("10.0.0.2"))

    let refused = await kube.call("kube_status", ["context": "prod"])
    #expect(refused.isError == true && text(refused).contains("isn't allowed") && text(refused).contains("test, dev"))
    let unknown = await kube.call("kube_status", ["context": "nowhere"])
    #expect(unknown.isError == true)
    let missing = await tools(stub).call("kube_status", ["context": "gone"])
    #expect(missing.isError == true && text(missing).contains("No context gone") && text(missing).contains("test, dev, prod"))
    #expect(!stub.contexts.contains("prod"))

    _ = await kube.call("kube_get", ["kind": "nodes"])
    #expect(stub.contexts == ["test"])
    // KUBE_CONTEXT, when allowed, is the default; when not, refused too.
    let preset = tools(stub, .init(defaultContext: "dev", allowedContexts: ["test", "dev"]))
    #expect(try json(await preset.call("kube_get", ["kind": "nodes"]))["context"] as? String == "dev")
    let wrong = tools(stub, .init(defaultContext: "prod", allowedContexts: ["test"]))
    #expect(await wrong.call("kube_get", ["kind": "nodes"]).isError == true)
    // With no list, any context, and the current one by default.
    #expect(try json(await tools(stub).call("kube_get", ["kind": "nodes"]))["context"] as? String == "prod")
}

@Test func theNamespaceFilterLimitsEveryList() async throws {
    let stub = Stub([
        "/api/v1/namespaces": #"{"items":[{"metadata":{"name":"shop"}},{"metadata":{"name":"kube-system"}},{"metadata":{"name":"billing"}}]}"#,
        "/api/v1/namespaces/shop/pods": #"{"items":[{"metadata":{"name":"web-1","namespace":"shop"},"spec":{"containers":[{"name":"app"}]},"status":{"phase":"Running"}}]}"#,
    ])
    let kube = tools(stub, .init(namespaces: ["shop", "billing"]))
    let pods = try json(await kube.call("kube_get", ["kind": "po"]))
    #expect(pods["count"] as? Int == 1)
    #expect(stub.asked("/api/v1/namespaces/shop/pods").count == 1 && stub.asked("/api/v1/namespaces/billing/pods").count == 1)
    #expect(stub.asked("/api/v1/pods").isEmpty)
    let refused = await kube.call("kube_get", ["kind": "pods", "namespace": "kube-system"])
    #expect(refused.isError == true && text(refused).contains("isn't allowed"))
    #expect(await kube.call("kube_logs", ["name": "x", "namespace": "kube-system"]).isError == true)
    let namespaces = try json(await kube.call("kube_get", ["kind": "ns"]))
    #expect((namespaces["items"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["shop", "billing"])
}

// MARK: - Status

private let pods = #"""
{"items":[
 {"metadata":{"name":"web-1","namespace":"shop","creationTimestamp":"\#(at(600))","labels":{"app":"web"}},
  "spec":{"nodeName":"n1","containers":[{"name":"app","resources":{"limits":{"memory":"100Mi","cpu":"500m"},"requests":{"memory":"50Mi","cpu":"100m"}}}]},
  "status":{"phase":"Running","containerStatuses":[{"name":"app","ready":false,"restartCount":7,
   "state":{"waiting":{"reason":"CrashLoopBackOff","message":"back-off 5m0s restarting failed container"}},
   "lastState":{"terminated":{"reason":"OOMKilled","exitCode":137,"finishedAt":"\#(at(10))"}}}]}},
 {"metadata":{"name":"web-2","namespace":"shop","creationTimestamp":"\#(at(600))","labels":{"app":"web"}},
  "spec":{"nodeName":"n2","containers":[{"name":"app"}]},
  "status":{"phase":"Running","containerStatuses":[{"name":"app","ready":true,"restartCount":0,"state":{"running":{"startedAt":"\#(at(600))"}}}]}},
 {"metadata":{"name":"api-0","namespace":"billing","creationTimestamp":"\#(at(5))"},
  "spec":{"containers":[{"name":"api"}]},
  "status":{"phase":"Pending","conditions":[{"type":"PodScheduled","status":"False","reason":"Unschedulable","message":"0/2 nodes are available: 2 Insufficient memory."}]}},
 {"metadata":{"name":"migrate-abc","namespace":"billing","creationTimestamp":"\#(at(300))"},
  "spec":{"containers":[{"name":"m"}]},
  "status":{"phase":"Succeeded","containerStatuses":[{"name":"m","ready":false,"restartCount":0,"state":{"terminated":{"reason":"Completed","exitCode":0}}}]}}
]}
"""#

private let jobs = #"""
{"items":[
 {"metadata":{"name":"report-1","namespace":"billing","creationTimestamp":"\#(at(180))","ownerReferences":[{"kind":"CronJob","name":"report","controller":true}]},
  "spec":{"completions":1},"status":{"failed":3,"conditions":[{"type":"Failed","status":"True","reason":"BackoffLimitExceeded","message":"Job has reached the specified backoff limit","lastTransitionTime":"\#(at(170))"}]}},
 {"metadata":{"name":"report-2","namespace":"billing","creationTimestamp":"\#(at(60))","ownerReferences":[{"kind":"CronJob","name":"report","controller":true}]},
  "spec":{"completions":1},"status":{"succeeded":1,"completionTime":"\#(at(55))","conditions":[{"type":"Complete","status":"True"}]}},
 {"metadata":{"name":"cleanup","namespace":"shop","creationTimestamp":"\#(at(40))"},
  "spec":{"completions":1},"status":{"failed":1,"conditions":[{"type":"Failed","status":"True","reason":"DeadlineExceeded","message":"Job was active longer than specified deadline","lastTransitionTime":"\#(at(20))"}]}}
]}
"""#

private let nodes = #"""
{"items":[
 {"metadata":{"name":"n1"},"status":{"nodeInfo":{"kubeletVersion":"v1.31.2"},"allocatable":{"cpu":"2","memory":"4Gi"},
  "conditions":[{"type":"Ready","status":"True"},{"type":"MemoryPressure","status":"True","lastTransitionTime":"\#(at(30))"}]}},
 {"metadata":{"name":"n2"},"status":{"nodeInfo":{"kubeletVersion":"v1.31.2"},"allocatable":{"cpu":"2","memory":"4Gi"},
  "conditions":[{"type":"Ready","status":"False","message":"Kubelet stopped posting node status.","lastTransitionTime":"\#(at(15))"}]}}
]}
"""#

private func cluster(logs: [String: String] = [:]) -> Stub {
    Stub([
        "/api/v1/nodes": nodes,
        "/api/v1/pods": pods,
        "/apis/batch/v1/jobs": jobs,
        "/apis/apps/v1/deployments": #"{"items":[{"metadata":{"name":"web","namespace":"shop"},"spec":{"replicas":3,"selector":{"matchLabels":{"app":"web"}}},"status":{"readyReplicas":1,"conditions":[{"type":"Available","status":"False","message":"Deployment does not have minimum availability."}]}},{"metadata":{"name":"ok","namespace":"shop"},"spec":{"replicas":2},"status":{"readyReplicas":2}}]}"#,
        "/api/v1/persistentvolumeclaims": #"{"items":[{"metadata":{"name":"data","namespace":"billing","creationTimestamp":"\#(at(30))"},"spec":{"storageClassName":"fast"},"status":{"phase":"Pending"}},{"metadata":{"name":"bound","namespace":"shop"},"status":{"phase":"Bound"}}]}"#,
        "/version": #"{"gitVersion":"v1.31.2"}"#,
        "/api/v1/events": #"""
        {"items":[
         {"metadata":{"name":"e1","namespace":"shop"},"type":"Warning","reason":"BackOff","message":"Back-off restarting failed container app","count":3,
          "involvedObject":{"kind":"Pod","name":"web-1","namespace":"shop"},"firstTimestamp":"\#(at(50))","lastTimestamp":"\#(at(20))"},
         {"metadata":{"name":"e2","namespace":"shop"},"type":"Warning","reason":"BackOff","message":"Back-off restarting failed container app (newest)","count":2,
          "involvedObject":{"kind":"Pod","name":"web-1","namespace":"shop"},"firstTimestamp":"\#(at(15))","lastTimestamp":"\#(at(2))"},
         {"metadata":{"name":"e3","namespace":"billing"},"type":"Warning","reason":"FailedScheduling","message":"0/2 nodes are available","count":1,
          "involvedObject":{"kind":"Pod","name":"api-0","namespace":"billing"},"eventTime":"\#(at(4)).123456Z"},
         {"metadata":{"name":"old","namespace":"shop"},"type":"Warning","reason":"Unhealthy","message":"old probe failure","count":9,
          "involvedObject":{"kind":"Pod","name":"web-2","namespace":"shop"},"firstTimestamp":"\#(at(200))","lastTimestamp":"\#(at(150))"},
         {"metadata":{"name":"normal","namespace":"shop"},"type":"Normal","reason":"Pulled","message":"pulled","count":1,
          "involvedObject":{"kind":"Pod","name":"web-2","namespace":"shop"},"lastTimestamp":"\#(at(3))"}
        ]}
        """#,
    ], logs: logs)
}

@Test func statusTellsOnlyWhatNeedsAttention() async throws {
    let stub = cluster()
    let answer = try json(await tools(stub).call("kube_status", [:]))
    #expect(answer["context"] as? String == "prod" && answer["version"] as? String == "v1.31.2")
    let nodeList = try #require((answer["nodes"] as? [String: Any])?["list"] as? [[String: Any]])
    #expect((answer["nodes"] as? [String: Any])?["ready"] as? String == "1/2")
    #expect(nodeList.first { $0["name"] as? String == "n1" }?["status"] as? String == "Ready, MemoryPressure")
    #expect(nodeList.first { $0["name"] as? String == "n2" }?["why"] as? String == "Kubelet stopped posting node status.")

    let troubled = try #require(answer["pods_not_ok"] as? [String: [[String: Any]]])
    #expect(troubled["shop"]?.map { $0["pod"] as? String } == ["web-1"])
    #expect(troubled["shop"]?.first?["status"] as? String == "CrashLoopBackOff" && troubled["shop"]?.first?["restarts"] as? Int == 7)
    #expect(troubled["billing"]?.first?["why"] as? String == "0/2 nodes are available: 2 Insufficient memory.")
    // Completed pods are well.
    #expect(!text(await tools(stub).call("kube_status", [:])).contains("migrate-abc"))

    let workloads = try #require(answer["workloads_not_ready"] as? [[String: Any]])
    #expect(workloads.count == 1 && workloads[0]["name"] as? String == "web" && workloads[0]["ready"] as? String == "1/3")
    let restarted = try #require(answer["restarted_last_hour"] as? [[String: Any]])
    #expect(restarted.first?["pod"] as? String == "web-1" && (restarted.first?["last"] as? [String: Any])?["reason"] as? String == "OOMKilled")
    #expect((answer["volume_claims_not_bound"] as? [[String: Any]])?.map { $0["name"] as? String } == ["data"])
    // The cronjob's last run succeeded: its older failure isn't news. The standalone job's is.
    let failed = try #require(answer["jobs_failed"] as? [[String: Any]])
    #expect(failed.map { $0["job"] as? String } == ["cleanup"])
}

// MARK: - Errors

@Test func errorsAreGroupedAndKeptToThePeriod() async throws {
    let crash = "2026-12-17T11:49:58.000000001Z panic: out of memory\n2026-12-17T11:49:59.5Z exiting\n"
    let stub = cluster(logs: ["/api/v1/namespaces/shop/pods/web-1/log": crash])
    let answer = try json(await tools(stub).call("kube_errors", ["since": "1h"]))
    let period = try #require(answer["period"] as? [String: String])
    #expect(period["since"] == at(60) && period["until"] == at(0))

    let warnings = try #require(answer["warnings"] as? [[String: Any]])
    // web-1's two BackOff events are one group; the 2½-hour-old one and the Normal one are left out.
    #expect(warnings.count == 2)
    let backOff = try #require(warnings.first { $0["reason"] as? String == "BackOff" })
    #expect(backOff["count"] as? Int == 5 && backOff["object"] as? String == "Pod/web-1")
    #expect(backOff["first"] as? String == at(50) && backOff["last"] as? String == at(2))
    #expect(backOff["message"] as? String == "Back-off restarting failed container app (newest)")
    // An event with only a micro-time is read too.
    #expect(warnings.contains { $0["reason"] as? String == "FailedScheduling" && $0["last"] as? String == at(4) })
    #expect(!text(await tools(stub).call("kube_errors", [:])).contains("old probe failure"))

    let containers = try #require(answer["containers"] as? [[String: Any]])
    let web = try #require(containers.first { $0["pod"] as? String == "web-1" })
    #expect(web["state"] as? String == "CrashLoopBackOff" && web["in_period"] as? Bool == true)
    #expect((web["last_termination"] as? [String: Any])?["exit_code"] as? Int == 137)
    #expect(web["log_tail"] as? [String] == ["2026-12-17T11:49:58.000000001Z panic: out of memory", "2026-12-17T11:49:59.5Z exiting"])
    let asked = try #require(stub.asked("/api/v1/namespaces/shop/pods/web-1/log").first)
    #expect(asked["previous"] == "true" && asked["container"] == "app" && asked["tailLines"] == "15")

    // Only the job that failed in the period; the cronjob's run failed hours ago.
    #expect((answer["jobs_failed"] as? [[String: Any]])?.map { $0["job"] as? String } == ["cleanup"])
    #expect((answer["nodes"] as? [[String: Any]])?.compactMap { $0["node"] as? String }.sorted() == ["n1", "n2"])

    // A period before the crash: none of it, and no log read.
    let earlier = cluster(logs: ["/api/v1/namespaces/shop/pods/web-1/log": crash])
    let before = try json(await tools(earlier).call("kube_errors", ["since": .string(at(240)), "until": .string(at(100))]))
    #expect((before["warnings"] as? [[String: Any]])?.map { $0["reason"] as? String } == ["Unhealthy"])
    #expect(((before["containers"] as? [[String: Any]]) ?? []).allSatisfy { $0["log_tail"] == nil && $0["in_period"] == nil })
    #expect(earlier.asked("/api/v1/namespaces/shop/pods/web-1/log").isEmpty)
    #expect(before["events_note"] != nil)
}

// MARK: - Logs

@Test func logsAreReadForAPeriodAndFiltered() async throws {
    let log = """
    2026-12-17T11:00:00.000000000Z level=info msg="started"
    2026-12-17T11:10:00.000000000Z level=error msg="db timeout"
    2026-12-17T11:20:00.000000000Z {"level":"info","msg":"no error here"}
    2026-12-17T11:30:00.000000000Z Exception in thread "main" java.lang.IllegalStateException: boom
    2026-12-17T11:30:00.100000000Z \tat com.shop.Main.run(Main.java:42)
    2026-12-17T11:50:00.000000000Z level=error msg="after the period"

    """
    let stub = Stub(["/api/v1/namespaces/shop/pods/web-1": #"{"metadata":{"name":"web-1","namespace":"shop"},"spec":{"containers":[{"name":"app"}]}}"#],
                    logs: ["/api/v1/namespaces/shop/pods/web-1/log": log])
    let kube = tools(stub)
    let period = text(await kube.call("kube_logs", ["name": "web-1", "namespace": "shop", "since": "2026-12-17T11:00:00Z", "until": "2026-12-17T11:40:00Z"]))
    let query = try #require(stub.asked("/api/v1/namespaces/shop/pods/web-1/log").first)
    #expect(query["sinceTime"] == "2026-12-17T11:00:00Z" && query["timestamps"] == "true" && query["container"] == "app")
    #expect(period.contains("db timeout") && !period.contains("after the period"))
    #expect(period.contains("2026-12-17T11:10:00Z level=error"))

    let errors = text(await kube.call("kube_logs", ["name": "web-1", "namespace": "shop", "errors_only": true]))
    #expect(errors.contains("db timeout") && errors.contains("IllegalStateException") && errors.contains("Main.java:42") && errors.contains("after the period"))
    #expect(!errors.contains("started") && !errors.contains("no error here"))
    #expect(errors.contains("4 of 4 lines errors only (of 6 read)"))

    let grep = text(await kube.call("kube_logs", ["name": "pod/web-1", "namespace": "shop", "grep": "TIMEOUT|boom", "tail": 1]))
    #expect(grep.contains("boom") && !grep.contains("db timeout") && grep.contains("1 of 2 lines"))
    #expect(await kube.call("kube_logs", ["name": "web-1", "namespace": "shop", "grep": "("]).isError == true)
    // Without a period, the newest lines however old.
    _ = await kube.call("kube_logs", ["name": "web-1", "namespace": "shop", "previous": true])
    let last = try #require(stub.asked("/api/v1/namespaces/shop/pods/web-1/log").last)
    #expect(last["sinceTime"] == nil && last["previous"] == "true" && last["tailLines"] == "200")
}

@Test func aWorkloadsLogsMergeItsPodsByTime() async throws {
    let pod = { (name: String) in #"{"metadata":{"name":"\#(name)","namespace":"shop","labels":{"app":"web"}},"spec":{"containers":[{"name":"app"}]}}"# }
    let stub = Stub([
        "/apis/apps/v1/namespaces/shop/deployments/web": #"{"metadata":{"name":"web","namespace":"shop"},"spec":{"selector":{"matchLabels":{"app":"web"},"matchExpressions":[{"key":"tier","operator":"NotIn","values":["cache"]}]}}}"#,
        "/api/v1/namespaces/shop/pods": "{\"items\":[\(pod("web-b")),\(pod("web-a"))]}",
    ], logs: [
        "/api/v1/namespaces/shop/pods/web-a/log": "2026-12-17T11:00:01Z a-first\n2026-12-17T11:00:03Z a-second\n",
        "/api/v1/namespaces/shop/pods/web-b/log": "2026-12-17T11:00:02Z b-first\n",
    ])
    let answer = text(await tools(stub).call("kube_logs", ["name": "deployment/web", "namespace": "shop"]))
    #expect(stub.asked("/api/v1/namespaces/shop/pods").first?["labelSelector"] == "app=web,tier notin (cache)")
    let lines = answer.split(separator: "\n").dropFirst().map(String.init)
    #expect(lines == ["2026-12-17T11:00:01Z [web-a/app] a-first", "2026-12-17T11:00:02Z [web-b/app] b-first", "2026-12-17T11:00:03Z [web-a/app] a-second"])
    #expect(answer.hasPrefix("Logs of deployment/web in shop, 2 pods"))
}

// MARK: - Events

@Test func eventsAreAskedByTheirFieldsAndKeptToThePeriod() async throws {
    let stub = cluster()
    let answer = try json(await tools(stub).call("kube_events", ["type": "warning", "kind": "pods", "name": "web-1", "since": "30m"]))
    #expect(stub.asked("/api/v1/events").first?["fieldSelector"] == "type=Warning,involvedObject.kind=Pod,involvedObject.name=web-1")
    // The stub ignores the selector: the period alone leaves out the older ones.
    let events = try #require(answer["events"] as? [[String: Any]])
    #expect(events.first?["reason"] as? String == "BackOff" && events.first?["last"] as? String == at(2))
    #expect(!events.contains { $0["message"] as? String == "old probe failure" })
}

// MARK: - Objects

@Test func secretsShowTheirKeysNeverTheirValues() async throws {
    let secret = #"""
    {"kind":"Secret","apiVersion":"v1","type":"Opaque",
     "metadata":{"name":"db","namespace":"shop","managedFields":[{"manager":"kubectl"}],
                 "annotations":{"kubectl.kubernetes.io/last-applied-configuration":"{\"data\":{\"password\":\"c2VjcmV0\"}}","note":"c2VjcmV0"}},
     "data":{"password":"c2VjcmV0","user":"YWRtaW4="},"stringData":{"token":"plain-secret"}}
    """#
    let stub = Stub(["/api/v1/namespaces/shop/secrets/db": secret, "/api/v1/namespaces/shop/secrets": "{\"items\":[\(secret)]}"])
    let kube = tools(stub)
    for answer in [
        text(await kube.call("kube_get", ["kind": "secrets", "namespace": "shop"])),
        text(await kube.call("kube_get", ["kind": "secret", "name": "db", "namespace": "shop"])),
        text(await kube.call("kube_get", ["kind": "secret", "name": "db", "namespace": "shop", "format": "json"])),
        text(await kube.call("kube_describe", ["kind": "secret", "name": "db", "namespace": "shop"])),
    ] {
        #expect(!answer.contains("c2VjcmV0") && !answer.contains("YWRtaW4=") && !answer.contains("plain-secret"), "\(answer)")
        #expect(answer.contains("password") && answer.contains("user"))
        #expect(!answer.contains("managedFields") && !answer.contains("last-applied"))
    }
    let listed = try json(await kube.call("kube_get", ["kind": "secrets", "namespace": "shop"]))
    #expect((listed["items"] as? [[String: Any]])?.first?["keys"] as? [String] == ["password", "user", "token"])
}

@Test func oneObjectIsFoundByItsNameAcrossNamespaces() async throws {
    let stub = Stub([
        "/apis/apps/v1/deployments": #"{"items":[{"metadata":{"name":"web","namespace":"shop","creationTimestamp":"\#(at(90))","managedFields":[{}]},"spec":{"replicas":2,"selector":{"matchLabels":{"app":"web"}},"template":{"spec":{"containers":[{"name":"app","image":"shop/web:1.2"}]}}},"status":{"readyReplicas":2,"updatedReplicas":2,"availableReplicas":2,"conditions":[{"type":"Available","status":"True"}]}}]}"#,
        "/api/v1/namespaces/shop/pods": pods,
        "/api/v1/namespaces/shop/events": #"{"items":[{"type":"Normal","reason":"ScalingReplicaSet","message":"Scaled up","lastTimestamp":"\#(at(5))","involvedObject":{"kind":"Deployment","name":"web"}}]}"#,
    ])
    let kube = tools(stub)
    let yaml = text(await kube.call("kube_get", ["kind": "deploy", "name": "web"]))
    #expect(stub.asked("/apis/apps/v1/deployments").first?["fieldSelector"] == "metadata.name=web")
    #expect(yaml.contains("image: shop/web:1.2") && !yaml.contains("managedFields"))

    let described = try json(await kube.call("kube_describe", ["kind": "deployments", "name": "web"]))
    #expect((described["replicas"] as? [String: Any])?["ready"] as? String == "2/2")
    #expect(described["images"] as? String == "shop/web:1.2")
    #expect((described["events"] as? [[String: Any]])?.first?["reason"] as? String == "ScalingReplicaSet")
    #expect(stub.asked("/api/v1/namespaces/shop/events").first?["fieldSelector"] == "involvedObject.name=web,involvedObject.kind=Deployment,involvedObject.namespace=shop")
    #expect(stub.asked("/api/v1/namespaces/shop/pods").first?["labelSelector"] == "app=web")
    #expect(await kube.call("kube_get", ["kind": "gizmos"]).isError == true)
}

// MARK: - Top

@Test func topFlagsPodsNearTheirLimitsAndSaysWhenMetricsAreMissing() async throws {
    let missing = await tools(cluster()).call("kube_top", [:])
    #expect(missing.isError == true && text(missing).contains("no metrics server"))

    let stub = cluster()
    stub.answers["/apis/metrics.k8s.io/v1beta1/nodes"] = #"{"items":[{"metadata":{"name":"n1"},"usage":{"cpu":"1500m","memory":"2Gi"}},{"metadata":{"name":"n2"},"usage":{"cpu":"100m","memory":"1Gi"}}]}"#
    stub.answers["/apis/metrics.k8s.io/v1beta1/pods"] = #"{"items":[{"metadata":{"name":"web-1","namespace":"shop"},"containers":[{"name":"app","usage":{"cpu":"490m","memory":"95Mi"}}]},{"metadata":{"name":"web-2","namespace":"shop"},"containers":[{"name":"app","usage":{"cpu":"10m","memory":"300Mi"}}]}]}"#
    let answer = try json(await tools(stub).call("kube_top", [:]))
    let nodeRows = try #require(answer["nodes"] as? [[String: Any]])
    #expect(nodeRows.first?["node"] as? String == "n1" && nodeRows.first?["cpu_of_allocatable"] as? String == "75%")
    let podRows = try #require(answer["pods"] as? [[String: Any]])
    #expect(podRows.map { $0["pod"] as? String } == ["web-1", "web-2"])
    #expect(podRows.first?["memory_of_limit"] as? String == "95%" && podRows.first?["cpu_limit"] as? String == "500m")
    let near = try #require(answer["near_limits"] as? [[String: Any]])
    #expect(near.count == 1 && (near.first?["flags"] as? [String])?.count == 2)
    #expect(stub.asked("/api/v1/pods").first?["fieldSelector"] == "status.phase=Running")
    let byMemory = try json(await tools(stub).call("kube_top", ["what": "pods", "sort": "memory"]))
    #expect((byMemory["pods"] as? [[String: Any]])?.first?["pod"] as? String == "web-2" && byMemory["nodes"] == nil)
}

@Test func everyKubeToolOnlyReads() throws {
    let kube = tools(Stub([:]))
    #expect(kube.tools.map(\.name) == ["kube_contexts", "kube_compare_deployments", "kube_status", "kube_errors", "kube_logs", "kube_events", "kube_top", "kube_get", "kube_describe"])
    #expect(kube.tools.allSatisfy { $0.annotations.readOnlyHint == true })
    #expect(kube.instructions.contains("kube_status") && kube.instructions.contains("kube_errors"))
}

@Test func errorLinesAreToldApart() {
    for line in ["level=error msg=x", #"{"level":"error","msg":"x"}"#, "E1217 09:00:00.000 1 main.go:1] boom", "panic: nil map", "java.lang.NullPointerException",
                 "\tat com.x.Y.z(Y.java:1)", "Traceback (most recent call last):", "[ERROR] failed"] {
        #expect(KubeTools.looksLikeError(Substring(line)), "\(line)")
    }
    for line in ["level=info msg=\"no error\"", #"{"level":"debug","msg":"error budget fine"}"#, "I1217 09:00:00.000 1 main.go:1] error-free", "GET /health 200"] {
        #expect(!KubeTools.looksLikeError(Substring(line)), "\(line)")
    }
}

@Test func comparisonChecksBothContextAndNamespacePermissions() async throws {
    let kube = tools(Stub([:]), .init(allowedContexts: ["dev", "test"], namespaces: ["web"]))
    let wrong = await kube.call("kube_compare_deployments", ["context": "dev", "other_context": "prod", "namespace": "web"])
    #expect(wrong.isError == true)
    let hidden = await kube.call("kube_compare_deployments", ["context": "dev", "other_context": "test", "namespace": "private"])
    #expect(hidden.isError == true)
}

@Test func deploymentComparisonShowsDriftWithoutPrivateValues() async throws {
    let path = "/apis/apps/v1/namespaces/shop/deployments"
    let left = Stub([path: #"{"items":[{"metadata":{"name":"api","annotations":{"secret-key":"private-a"}},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"web:1","env":[{"name":"PASSWORD","value":"private-a"}],"resources":{"limits":{"cpu":"1"}}}]}}}},{"metadata":{"name":"old"},"spec":{}}]}"#])
    let right = Stub([path: #"{"items":[{"metadata":{"name":"api","annotations":{"secret-key":"private-b"}},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"web:1","env":[{"name":"PASSWORD","value":"private-b"}],"resources":{"limits":{"cpu":"2"}}}]}}}},{"metadata":{"name":"new"},"spec":{}}]}"#])
    let (contexts, current) = try KubeConfig.parse(Data(kubeconfig.utf8))
    let kube = KubeTools(settings: .init(), contexts: contexts, current: current, now: noon) {
        ($0.name == "dev" ? left : right).api($0)
    }
    let response = await kube.call("kube_compare_deployments", ["context": "dev", "other_context": "prod", "namespace": "shop"])
    let result = try json(response)
    let differences = try #require(result["differences"] as? [[String: Any]])
    #expect(differences.compactMap { $0["change"] as? String } == ["modified", "added", "removed"])
    let paths = try #require(differences.first?["changed_paths"] as? [String])
    #expect(paths.contains("spec.template.spec.containers[0].env[0].value"))
    #expect(paths.contains("spec.template.spec.containers[0].resources.limits.cpu"))
    #expect(paths.contains("metadata.annotations"))
    let focused = try json(await kube.call("kube_compare_deployments", ["context": "dev", "other_context": "prod", "namespace": "shop", "name": "api"]))
    #expect(focused["compared"] as? Int == 1)
    #expect(left.asked(path).last?["fieldSelector"] == "metadata.name=api")
    #expect(right.asked(path).last?["fieldSelector"] == "metadata.name=api")
    for word in ["private-", "secret-key", "PASSWORD"] { #expect(!text(response).contains(word)) }
}

@Test func deploymentNoiseIsIgnored() throws {
    let a = try #require(JSONNode.parse(#"{"metadata":{"resourceVersion":"1","annotations":{"deployment.kubernetes.io/revision":"4"}},"spec":{"paused":false,"replicas":1},"status":{"readyReplicas":1}}"#))
    let b = try #require(JSONNode.parse(#"{"metadata":{"resourceVersion":"2"},"spec":{"replicas":1,"paused":false}}"#))
    #expect(KubeTools.deploymentPaths(a, b).isEmpty)
}
