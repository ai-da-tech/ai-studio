import AgentClients
import AgentKit
import Containers
import BuiltinTools
import Environments
import Foundation
import MCPKit
import Observation
import Orchestration
import Store

/// AI Studio's tools for agents' own programs, over the tool bridge and, for a host elsewhere, its relay.
extension AgentSession {
    /// AI Studio's tools as an MCP server for the agent's program — Claude Code, Codex, any ACP agent — so each works by
    /// the same scenario: the project's tasks and MCP servers, `present_plan` in Plan, every call through this
    /// conversation's mode and permission gate. On this Mac the program starts `AIStudio mcp tools` itself; on an SSH
    /// host, in a Docker Sandbox it reaches one here through `HostSocketRelay`.
    func studioTools(on host: any ProjectHost) async -> StudioToolsServer? {
        guard let executable = Bundle.main.executablePath else { return nil }
        await prepareTools()
        // A resumed program remembers the briefing, but a new Studio session has no skill cache.
        // Restore the role's tools before the program lists them, without repeating the briefing.
        await prepareBridgeSkills()
        guard !Task.isCancelled else { return nil }
        bridgedRevision = projectToolRevision()
        bridgedServers = serverToolNames()
        bridgeSpecs = nil
        if bridgeToken == nil {
            bridgeToken = try? ToolBridge.shared.register(.init(
                tools: { [weak self] in await self?.listedTools() ?? [] },
                call: { [weak self] name, arguments in
                    await self?.bridgedCall(name, arguments) ?? ToolResult("The conversation is gone.", isError: true)
                }
            ))
        }
        guard let bridgeToken else { return nil }
        let local = StudioToolsServer(executable: executable, environment: ToolBridge.shared.environment(token: bridgeToken))
        if host is LocalHost { return local }
        toolsRelay?.stop()
        let relay = HostSocketRelay(host: host, serve: ProcessLaunch(executable: executable, arguments: local.arguments, environment: local.environment))
        do {
            let connect = try await relay.start()
            toolsRelay = relay
            return StudioToolsServer(executable: connect.executable, arguments: connect.arguments, environment: [:])
        } catch {
            toolsProblem = error.localizedDescription
            return nil
        }
    }

    /// Share descriptions across clients. Calls still resolve the current tool and check permissions each time.
    private func listedTools() -> [ToolSpec] {
        guard let token = bridgeToken else { return [] }
        let engine = UserDefaults.standard.string(forKey: "ContainersEngine") ?? ""
        let servers = serverToolNames()
        if let bridgeSpecs, bridgeEngine == engine, listedServers == servers { return bridgeSpecs }
        listedServers = servers
        bridgeEngine = engine
        let specs = withObservationTracking {
            bridgeDefers ? ToolLoading.bridged(bridgedTools(), loading: bridgeLoading) : ToolLoading.staticBridge(bridgedTools())
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.bridgeToken == token else { return }
                self.bridgeSpecs = nil
                ToolBridge.shared.toolsChanged(token)
            }
        }
        bridgeSpecs = specs
        return specs
    }

    /// What the program gets: AI Studio's own tools its rules allow — the screen and the Mac's apps' windows, runs,
    /// debugging, simulators and devices, @lead's tasks, the task's diff, the project's MCP servers — passing the task
    /// on and asking another agent, and in Plan the way to present its plan. Files and the shell are its own.
    func bridgedTools() -> [any AgentKit.Tool] {
        let rules = policy(agent)
        // One scenario for every engine: the tools AI Studio's own agents have, but files and the shell, reach Claude
        // Code and Codex too (the user, 2026-12-16: @architect on Claude Code had no screenshot nor the apps' windows).
        let own = baseTools().filter { !Self.programsOwn.contains($0.spec.name) }
        var tools = rules.allowed(own + extraTools(agent) + dockerTools) + consultingTools(rules)
        // The program reads this list once, as it starts: hand_off and ask_agent are always in it, refusing while
        // nobody can take the call, so one added later is reached — Codex, started as AI Studio opened, had neither
        // and went looking for Orca's command line to pass the task on (the user, 2026-12-15).
        if !tools.contains(where: { $0.spec.name == "hand_off" }) {
            let why = rules.canConsult
                ? "No other agent on this project can take it now: the user adds agents on the project's Agents page. Say so and stop."
                : "Only the team's lead passes tasks on and asks the others: report to it instead."
            tools.append(HandOffTool(agents: [], refusal: { why }) { _, _ in })
            tools.append(AskAgentTool(agents: [], refusal: { why }) { _, _ in "" })
        }
        if rules.tools != .none, setsSkills(agent.id), let loadedSkills, loadedSkills.agent == agent.id {
            tools += loadedSkills.book.tools
        }
        // Always there, refusing out of Plan: the program's tool list changing between turns made it read the
        // conversation anew instead of from its prompt cache.
        let handle = agent.id
        tools.append(PresentPlanTool(refusal: { [weak self] in
            await MainActor.run { self?.mode == .plan ? nil : "You aren't in plan mode: go on with the work." }
        }) { [weak self] plan in await self?.approveOwnPlan(plan, handle: handle) ?? false })
        return tools
    }

    /// What an agent's program does itself: its files and its shell, where the project is.
    static let programsOwn: Set<String> = HostTools.names

    private func prepareBridgeSkills() async {
        guard policy(agent).tools != .none, setsSkills(agent.id), loadedSkills?.agent != agent.id else { return }
        _ = await skillBook()
        bridgeSpecs = nil
    }

    /// The program that reads AI Studio's tools: `claude`, `claude-acp`, `codex`…
    private var bridgeProgram: String? {
        ExternalAgents.shared.cliAgent(for: agent)?.rawValue ?? ExternalAgents.shared.agent(for: agent)?.id ?? engineProgram?.rawValue
    }

    /// Only a program that reads the list again on `list_changed` gets the deferred tools behind `load_tools`.
    private var bridgeDefers: Bool { ToolLoading.refetchesOnListChange(program: bridgeProgram) }

    /// A new user turn for the program: tools it let go idle leave its list.
    func beginBridgeTurn() {
        deliveredSkills.beginTurn()
        if bridgeLoading.beginTurn() { bridgeListChanged() }
    }

    private func bridgeListChanged() {
        bridgeSpecs = nil
        if let bridgeToken { ToolBridge.shared.toolsChanged(bridgeToken) }
    }

    func bridgedCall(_ name: String, _ arguments: JSONValue) async -> ToolResult {
        if name == ToolLoading.documentationName, !bridgeDefers {
            let tools = bridgedTools()
            if !tools.contains(where: { $0.spec.name == name }) {
                return ToolLoading.documentation(arguments, among: tools)
            }
        }
        if name == ToolLoading.name {
            let tools = bridgedTools()
            let result = ToolLoading.result(arguments, among: tools)
            // The program reads its list again on the change notice; the tools come with the next step.
            if !result.isError, bridgeLoading.use(ToolLoading.requested(arguments)) { bridgeListChanged() }
            return result
        }
        if name == "use_skill" {
            let generation = conversationGeneration
            let handle = agent.id
            await prepareBridgeSkills()
            guard !Task.isCancelled, generation == conversationGeneration, agent.id == handle else {
                return ToolResult("The conversation changed. Retry in the current session.", isError: true)
            }
        }
        if name.hasPrefix("docker_"), let bridgeEngine,
           bridgeEngine != (UserDefaults.standard.string(forKey: "ContainersEngine") ?? "") {
            bridgeSpecs = nil
            if let bridgeToken { ToolBridge.shared.toolsChanged(bridgeToken) }
            return ToolResult("The selected container engine changed. Refresh the tool list and check docker_engine_status before continuing.", isError: true)
        }
        guard let tool = bridgedTools().first(where: { $0.spec.name == name }) else {
            return ToolResult("There is no tool named \(name) here.", isError: true)
        }
        // A tool called without loading, by a name the program remembers, counts as loaded.
        if bridgeDefers, tool.deferrable, !bridgeLoading.names.contains(name), ToolLoading.defers(bridgedTools()),
           bridgeLoading.use([name]) { bridgeListChanged() }
        else if bridgeDefers, tool.deferrable { _ = bridgeLoading.use([name]) }
        let call = ToolCall(id: UUID().uuidString, name: name, arguments: arguments)
        let revision = projectToolRevision()
        switch await decide(call, spec: tool.spec(for: arguments)) {
        case .allow: break
        case .deny: return ToolResult("The user declined this action.", isError: true)
        case .refuse(let reason): return ToolResult(reason, isError: true)
        }
        if tool is MCPTool, revision != projectToolRevision() {
            return ToolResult("Project tools changed while waiting for approval. Refresh the list and request approval again.", isError: true)
        }
        do {
            let start = ProcessInfo.processInfo.systemUptime
            defer { StudioDiagnostics.recordTool(since: start) }
            if name.hasPrefix("docker_"), let index = turns.indices.last,
               let step = turns[index].transcript.steps.last(where: { $0.state == .running && ($0.tool == name || $0.subject == name) }) {
                let turn = turns[index].id
                let report = ToolProgress.reporter(id: step.id) { [weak self] event in
                    Task { @MainActor in
                        guard let self, self.turns.indices.contains(index), self.turns[index].id == turn,
                              self.turns[index].transcript.steps.contains(where: { $0.id == step.id && $0.state == .running }) else { return }
                        self.record(event, in: index)
                    }
                }
                return try await ToolProgress.$report.withValue(report) { try await tool.call(arguments) }
            }
            let result = try await tool.call(arguments)
            guard name == "use_skill", !Task.isCancelled else { return result }
            return deliveredSkills.deliver(result, arguments: arguments)
        } catch {
            return ToolResult("The tool failed: \(error.localizedDescription)", isError: true)
        }
    }

    /// The plan of one of AI Studio's own agents, shown as an ACP agent's is; approved, the conversation goes on in
    /// Accept edits — or Auto, if chosen — so what the plan does next runs.
    func approveOwnPlan(_ plan: String, handle: String) async -> Bool {
        let name = "\(handle).present_plan"
        let call = ToolCall(id: UUID().uuidString, name: name, arguments: .object(["plan": .string(plan)]))
        let spec = ToolSpec(name: name, description: "Approve the plan", risk: .write, alwaysAsks: true)
        let decision = await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation, requester: handle))
        }
        guard decision == .allow else { return false }
        if mode == .plan { chosenMode = .acceptEdits }
        lastMode = mode
        return true
    }

    /// What the agent is told of its mode with the question: Plan's rules — with `present_plan` when it has it — or
    /// that the plan is approved once it's left.
    func modeNote(presentsPlan: Bool = false) -> String? {
        defer { lastMode = mode }
        if mode == .plan { return presentsPlan ? AgentMode.planToolInstructions : AgentMode.planInstructions }
        if lastMode == .plan { return "Plan mode is over: the user approved going ahead. Carry out the plan." }
        return nil
    }

    /// The program's mode for this conversation: its plan, ask or read-only mode where the role may only read,
    /// else its name for the conversation's mode. Nil when the program has none that matches; the permission
    /// callback keeps refusing what the role may not do either way.
    private func wantedMode(in option: AgentConfigOption) -> String? {
        let readOnly = engineProgram != nil && policy(agent).tools == .readOnly
        return option.modeChoice(for: mode, readOnly: readOnly)
    }

    /// A new session's mode, set before its first question: Claude Code's adapter starts in its own Auto, where it
    /// decides itself what to run.
    func applyMode(to session: ExternalAgentSession) async {
        guard let index = agentOptions.firstIndex(where: \.isMode),
              let wanted = wantedMode(in: agentOptions[index]),
              wanted != agentOptions[index].currentValue else { return }
        agentOptions[index].currentValue = wanted
        try? await session.setOption(agentOptions[index].id, to: wanted)
    }

    /// Sets the external agent's own mode to the nearest of this one's, where it offers modes.
    /// Not remembered as the agent's option: the mode is the conversation's.
    func applyModeToExternal() {
        guard let session = external as? ExternalAgentSession,
              let index = agentOptions.firstIndex(where: \.isMode),
              let wanted = wantedMode(in: agentOptions[index]),
              wanted != agentOptions[index].currentValue else { return }
        let id = agentOptions[index].id
        agentOptions[index].currentValue = wanted
        Task { try? await session.setOption(id, to: wanted) }
    }
}
