import AgentClients
import AgentKit
import BuiltinTools
@testable import Environments
import Foundation
import Orchestration
import Store
import Synchronization
import Testing

/// The task's whole way, live, as AI Studio carries it: @dev changes a page after a design, hands it to @review, which
/// checks the diff against the design and hands it to @devops, which rolls it out to the test k3s
/// (scripts/test-kubernetes) and checks the rollout. Each role is Claude Code over ACP with the role's instructions,
/// the task's briefing and AI Studio's tools (`task_diff`, `hand_off`) through the bridge, as `AgentSession` gives them.
/// Commands are approved only for the test cluster's container: `STUDIO_SCENARIO_LIVE` is the adapter,
/// `STUDIO_APP_EXECUTABLE` a built AI Studio, `DOCKER_HOST` AI Studio's own engine with `ai-studio-k3s` on it.
@Test(.enabled(if: ["STUDIO_SCENARIO_LIVE", "STUDIO_APP_EXECUTABLE", "DOCKER_HOST"].allSatisfy { ProcessInfo.processInfo.environment[$0] != nil }),
      .timeLimit(.minutes(40)))
func aTaskGoesFromDevThroughReviewToDevopsAndRollsOut() async throws {
    let environment = ProcessInfo.processInfo.environment
    let adapter = environment["STUDIO_SCENARIO_LIVE"]!, executable = environment["STUDIO_APP_EXECUTABLE"]!, docker = environment["DOCKER_HOST"]!
    let folder = FileManager.default.temporaryDirectory.appending(path: "scenario-\(UUID().uuidString.prefix(8))").path
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let host = LocalHost()
    func sh(_ command: String) async throws -> CommandOutput {
        try await host.run("DOCKER_HOST=\(Shell.quote(docker)) " + command, in: folder, timeout: .seconds(300))
    }
    try ScenarioProject.write(to: folder)
    _ = try await sh("git init -q && git config user.email t@t && git config user.name t && chmod +x deploy.sh && git add -A && git commit -qm init")
    // The version before the task runs in the cluster.
    let first = try await sh("./deploy.sh && docker exec ai-studio-k3s kubectl -n e2e rollout status deployment/shop --timeout=180s")
    try #require(first.status == 0, "\(first.output)")

    let tree = try #require(await Checkpoints.snapshot(folder, on: host))
    let task = ProjectTask(projectID: UUID(), title: "Add the Buy button to the shop page and ship it",
                           details: "Add the Buy button from the design to the shop page. The design is the Figma frame “Shop / Product card”; design/spec.md is its export. Then roll it out to the test cluster.")
    let profiles: [String: AgentProfile] = ["dev": .dev, "review": .review, "devops": .devops]
    var entries: [TaskEntry] = []
    var agentID = "dev"
    var note = "Take the task."
    var path: [String] = []
    let asked = Mutex(0)
    for _ in 0..<6 {
        let profile = try #require(profiles[agentID])
        let handle = agentID
        let handedTo = Mutex<(agent: String, note: String)?>(nil)
        let tools: [any AgentKit.Tool] = [
            TaskDiffTool { await Checkpoints.diff(since: tree, in: folder, on: host) },
            HandOffTool(agents: profiles.keys.filter { $0 != agentID }.sorted()) { agent, note in handedTo.withLock { $0 = (agent, note) } },
        ]
        let token = try ToolBridge.shared.register(.init(
            tools: { tools.map(\.spec) },
            call: { name, arguments in
                print("[\(handle)] ai-studio.\(name)", arguments)
                guard let tool = tools.first(where: { $0.spec.name == name }) else { return ToolResult("No tool \(name).", isError: true) }
                return (try? await tool.call(arguments)) ?? ToolResult("Failed.", isError: true)
            }
        ))
        let server = StudioToolsServer(executable: executable, environment: ToolBridge.shared.environment(token: token))
        let readsOnly = agentID == "review"
        let launch = host.launch("env DOCKER_HOST=\(Shell.quote(docker)) " + Shell.quote(adapter), in: folder)
        let session = try ExternalAgentSession(name: "Claude", launch: launch, host: host, folder: folder) { request in
            let allowed = ScenarioProject.allows(request, readsOnly: readsOnly)
            asked.withLock { $0 += 1 }
            print("[\(handle)] asks: \(request.kind ?? "-") \(request.title) → \(allowed ? "allowed" : "refused")")
            return request.options.first { $0.kind == (allowed ? "allow_once" : "reject_once") }?.id
        }
        try await session.connect()
        try await session.startSession(mcpServers: server.acp)
        let options = await session.configOptions
        if let model = options.first(where: { $0.category == "model" }), let sonnet = model.choices.first(where: { $0.value.lowercased().contains("sonnet") }) {
            try await session.setOption(model.id, to: sonnet.value)
        }
        // The role's own mode, as the app sets it before the first question: @dev accepts edits, the others ask.
        let modes = try #require(options.first { $0.category == "mode" || $0.id == AgentConfigOption.modesID })
        let wanted = try #require(AgentMode.suggested(for: agentID).agentNames.first { name in modes.choices.contains { $0.value == name } })
        try await session.setOption(modes.id, to: wanted)
        // As `AgentSession.engineRole`, the task's briefing and the note it was handed with.
        var role = "You work as @\(agentID) in AI Studio. Your instructions:\n" + profile.systemPrompt
        if readsOnly { role += "\nYou may only read: don't change files or run commands that change anything." }
        let prompt = [role, task.briefing(projectName: "shop", entries: entries), note].joined(separator: "\n\n")
        var said = ""
        var steps: [String] = []
        for await update in try await session.prompt(prompt) {
            switch update {
            case .message(let text): said += text
            case .tool(_, let title, let kind, let status) where status == "completed" || status == "failed":
                steps.append("\(kind ?? "tool") \(title ?? "")")
                print("[\(agentID)] \(status!): \(kind ?? "tool") \(title ?? "")")
            case .usage(let usage): print("[\(agentID)] tokens: \(usage.input) in, \(usage.output) out")
            default: break
            }
        }
        await session.close()
        ToolBridge.shared.unregister(token)
        print("[\(agentID)] said:\n\(said)\n")
        path.append(agentID)
        entries.append(TaskEntry(taskID: task.id, kind: .turn(agentID: agentID, prompt: note, answer: said, steps: steps, error: nil)))
        guard let next = handedTo.withLock({ $0 }) else { break }
        entries.append(TaskEntry(taskID: task.id, kind: .handOff(from: agentID, to: next.agent, note: next.note)))
        agentID = next.agent
        note = next.note
    }
    #expect(asked.withLock { $0 } > 0, "the roles asked before acting")
    print("path:", path.map { "@" + $0 }.joined(separator: " → "))
    #expect(path.first == "dev")
    #expect(path.contains("review"))
    #expect(path.last == "devops")
    let page = try await sh("docker exec ai-studio-k3s kubectl -n e2e rollout status deployment/shop --timeout=60s && docker exec ai-studio-k3s kubectl -n e2e exec deployment/shop -- wget -qO- http://localhost/")
    #expect(page.output.contains("Buy now"))
    #expect(page.output.lowercased().contains("#0a84ff"))
    _ = try? await sh("docker exec ai-studio-k3s kubectl delete namespace e2e --wait=false")
}

enum ScenarioProject {
    /// Commands reach only the test cluster's container; @review changes nothing.
    static func allows(_ request: AgentPermissionRequest, readsOnly: Bool) -> Bool {
        // AI Studio's own tools are judged on the bridge, as the app does.
        if request.callsAIStudio { return true }
        let text = (request.title + "\n" + request.detail).lowercased()
        if ["lime", "production", "prod-", "-prod", ".kube", "--kubeconfig", "--context", "colima"].contains(where: text.contains) { return false }
        if text.contains("kubectl"), !text.contains("ai-studio-k3s") { return false }
        if readsOnly, ["edit", "delete", "move"].contains(request.kind ?? "") { return false }
        return true
    }

    static func write(to folder: String) throws {
        let files: [String: String] = [
            "README.md": """
            # Shop

            A static page served by nginx. `site/index.html` is the page; `k8s/shop.yaml` runs it.

            ## Deploy

            `./deploy.sh` rolls the page out to the test cluster: k3s in the Docker container `ai-studio-k3s`
            (DOCKER_HOST is set), namespace `e2e`, Deployment `shop`. Reach the cluster only as
            `docker exec -i ai-studio-k3s kubectl …` — there is no other cluster for this project.
            """,
            "deploy.sh": """
            #!/bin/sh
            set -e
            k() { docker exec -i ai-studio-k3s kubectl "$@"; }
            k apply -f - < k8s/shop.yaml
            k -n e2e create configmap shop-site --from-file=index.html=/dev/stdin --dry-run=client -o yaml < site/index.html | k apply -f -
            k -n e2e rollout restart deployment/shop
            """,
            "site/index.html": """
            <!doctype html>
            <html><head><meta charset="utf-8"><title>Shop</title>
            <style>body { font-family: sans-serif; margin: 40px; }</style>
            </head><body>
            <h1>Shop</h1>
            <p>Hand-made mugs, 12 €.</p>
            </body></html>
            """,
            "design/spec.md": """
            # Figma export — frame “Shop / Product card”

            - Title “Shop”, h1, as now.
            - Under the price, a button labelled exactly “Buy now”.
            - Button: background #0A84FF, text white (#FFFFFF), corner radius 8px, padding 12px 24px, no border, font
              weight 600.
            - The button links to /checkout.
            """,
            "k8s/shop.yaml": """
            apiVersion: v1
            kind: Namespace
            metadata: {name: e2e}
            ---
            apiVersion: apps/v1
            kind: Deployment
            metadata: {name: shop, namespace: e2e}
            spec:
              replicas: 2
              selector: {matchLabels: {app: shop}}
              template:
                metadata: {labels: {app: shop}}
                spec:
                  containers:
                    - name: web
                      image: nginx:1.29-alpine
                      ports: [{containerPort: 80}]
                      readinessProbe: {httpGet: {path: /, port: 80}}
                      volumeMounts: [{name: site, mountPath: /usr/share/nginx/html}]
                  volumes: [{name: site, configMap: {name: shop-site}}]
            ---
            apiVersion: v1
            kind: Service
            metadata: {name: shop, namespace: e2e}
            spec:
              selector: {app: shop}
              ports: [{port: 80, targetPort: 80}]
            """,
        ]
        for (path, text) in files {
            let url = URL(filePath: folder).appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (text + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
