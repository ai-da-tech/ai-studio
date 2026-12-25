import AgentClients
import AgentKit
import Containers
import BuiltinTools
import Environments
import Foundation
import Observation
import Orchestration
import Store

/// Agents' own programs — Claude Code, Codex, ACP agents — as a session's engine: started, asked, resumed, approved.
extension AgentSession {
    /// What starts the external agent this session's agent stands for; nil for AI Studio's own agents. `index` is
    /// the turn whose transcript shows how starting goes.
    func externalStart(turn index: Int) -> (@MainActor () async throws -> any CodingAgentSession)? {
        if let agent = ExternalAgents.shared.agent(for: self.agent) {
            return { try await self.externalSession(agent, turn: index) }
        }
        guard let agent = ExternalAgents.shared.cliAgent(for: self.agent) ?? engineProgram else { return nil }
        // In a Docker Sandbox project it works in a sandbox of its own; on this Mac, an SSH host or an Apple
        // container through its ACP adapter, which asks before it changes anything.
        if agent == .codex, let place = place(), !(place.host is SandboxHost) {
            return { try await self.codexSession(place, turn: index) }
        } else if let place = place(), !(place.host is SandboxHost), let adapter = ExternalAgents.shared.adapter(for: agent) {
            return { try await self.externalSession(adapter, turn: index) }
        }
        return { try await self.cliSession(agent, turn: index) }
    }

    /// The program an AI Studio agent (built-in or a team's) acts through when its engine is a subscription:
    /// Claude Code or Codex as an agent, with their own tools, asking before they change anything — a subscription
    /// reached as a bare model answers in text only and couldn't read a file. Its AI Studio tools — @lead's tasks
    /// and the project's MCP servers among them — reach the program through `AIStudio mcp tools`, wherever it runs.
    /// Nil for every other agent.
    var engineProgram: CLIAgent? {
        guard ExternalAgents.shared.cliAgent(for: agent) == nil, ExternalAgents.shared.agent(for: agent) == nil else { return nil }
        let rules = policy(agent)
        guard rules.tools != .none else { return nil }
        return rules.provider.program
    }

    /// Whose Tokens settings (Setup → Coding Agents) apply to this agent's turns: its engine's.
    var tokenSettingsID: String {
        (ExternalAgents.shared.cliAgent(for: agent) ?? engineProgram)?.rawValue ?? agent.id
    }

    /// The role's instructions, for the program that acts for it.
    var engineRole: String? {
        guard engineProgram != nil else { return nil }
        let instructions = agent.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = "You work as @\(agent.id) in AI Studio."
        if !instructions.isEmpty { text += " Your instructions:\n" + instructions }
        if let own = roleRules(agent.id) { text += "\n\n" + own }
        if policy(agent).tools == .readOnly {
            text += "\nYou may only read: don't change files or run commands that change anything. For visual or interaction checks, use the project's browser only within these permissions."
        }
        return text
    }


    /// Starts the external agent without a question, so its model, mode and effort can be chosen before the first one.
    func prepareExternal() {
        // Not before the task's own working copy is there: the program would start in the main one.
        guard !isRunning, !isPreparing, !needsOwnCopy(), externalAgentID != agent.id || external == nil || externalRoute != selectedRoute,
              let start = externalStart(turn: -1) else { return }
        closeExternal()
        isPreparing = true
        optionError = nil
        let handle = agent.id
        let route = selectedRoute
        preparing = Task {
            do {
                // The bridged tools are listed as the program starts: the role's skills found first.
                if setsSkills(handle) { _ = await skillBook() }
                try Task.checkCancellation()
                let session = try await start()
                if Task.isCancelled {
                    if external !== session { await session.close() }
                    throw CancellationError()
                }
                if agent.id == handle, selectedRoute == route {
                    externalRoute = route
                    external = session
                    externalAgentID = handle
                } else if external === session {
                    closeExternal()
                } else {
                    await session.close()
                }
            } catch {
                if !Task.isCancelled { optionError = error.localizedDescription }
            }
            isPreparing = false
            preparing = nil
            releaseCompletedTask()
        }
    }

    /// A turn of an external agent over ACP: started on the project's host the first time, it keeps its
    /// session; its messages and tool calls fill the transcript, its requests to act come to the approval bar.
    func askExternal(_ question: String, files: [URL] = [], start: @escaping @MainActor () async throws -> any CodingAgentSession) {
        let turn = Turn(agentID: self.agent.id, question: question, files: files)
        let question = MessageAttachments.prompt(question, files: files.map(TaskAttachments.forAgent))
        turns.append(turn)
        let index = turns.count - 1
        isRunning = true
        let route = selectedRoute
        let started = preparing
        if started == nil, externalAgentID != self.agent.id { closeExternal() }
        task = Task {
            do {
                // An agent being started for its options is waited for, then used.
                await started?.value
                try Task.checkCancellation()
                if externalAgentID != self.agent.id || externalRoute != route {
                    if let previous = externalRoute, previous.provider != route.provider {
                        claudeResume = nil
                        acpResume = nil
                    }
                    closeExternal()
                }
                // Some clients read tools/list only at launch. Keep the saved conversation, but
                // reconnect its program between turns when the project's MCP permissions change.
                if external != nil, bridgedRevision != projectToolRevision() || bridgedServers != serverToolNames() {
                    closeExternal()
                }
                if question == "/compact" { deliveredSkills = SkillDelivery() }
                beginBridgeTurn()
                await checkpoint()
                try Task.checkCancellation()
                if let size = await largeFinishedSession() {
                    try Task.checkCancellation()
                    // A new session for this turn, the task's history going with its first message.
                    closeExternal()
                    keptSession = nil
                    externalAsked = false
                    let shown = "\(size / 1000)K"
                    record(.text(String(localized: "A new session: the last one’s conversation had grown to \(shown) tokens, which every step would read again; the task’s history goes with the first message.") + "\n\n"), in: index)
                }
                // The last turn came near the budget without being stopped at it: this one may well be.
                if let note = Self.nearBudgetNote(last: index > 0 && turns[index - 1].agentID == self.agent.id ? turns[index - 1].usage : nil, stopped: lastExternalFinish == "budget",
                                                  budget: ProviderSettings.turnBudget(for: tokenSettingsID)) {
                    record(.text(note + "\n\n"), in: index)
                }
                // Before the program starts: it lists the bridged tools, `use_skill` among them, as it does.
                let skillsNote = externalAsked ? nil : await engineSkills()
                try Task.checkCancellation()
                let session = try await start()
                if Task.isCancelled {
                    if external !== session { await session.close() }
                    throw CancellationError()
                }
                if let problem = toolsProblem {
                    toolsProblem = nil
                    record(.text(String(localized: "Without AI Studio’s tools here: \(problem)") + "\n\n"), in: index)
                }
                externalRoute = route
                external = session
                externalAgentID = self.agent.id
                // Its first question carries the briefing, a session started for its options included.
                let preferMCP = MCPPreference.enabled
                let product = bridgeToken == nil || externalAsked ? nil : AgentProductNote.note(tools: bridgedTools(), external: true, preferMCP: preferMCP)
                let map = externalAsked ? nil : await projectMap()
                try Task.checkCancellation()
                var opening = externalAsked ? [] : [engineRole, product, skillsNote, briefing(), map].compactMap { $0 }
                if !sentServiceScope, bridgeToken != nil {
                    if externalAsked { opening.append(ToolLoading.serviceScope) }
                    sentServiceScope = true
                }
                if bridgeToken != nil, policy(agent).tools != .none {
                    if let update = ToolLoading.preferenceUpdate(enabled: preferMCP, previous: sentMCPPreference, resumed: externalAsked) {
                        opening.append(update)
                    }
                    sentMCPPreference = preferMCP
                }
                if let note = taskInstructions() { opening.append(note) }
                if let note = modeNote(presentsPlan: bridgeToken != nil) { opening.append(note) }
                externalAsked = true
                turns[index].engine = externalEngine
                let prompt = opening.isEmpty ? question : (opening + [question]).joined(separator: "\n\n")
                externalTurnOpen = true
                defer { if turns.last?.id == turn.id { externalTurnOpen = false } }
                pendingHandOff = nil
                await consumeExternal(try await session.prompt(prompt), in: index, session: session)
                // Kept, so the next launch goes on with this session rather than starting over from a summary.
                if let claude = session as? ClaudeCodeSession {
                    if let id = await claude.sessionID { keptSession = id } else if await claude.resumeFailed { keptSession = nil }
                }
            } catch is CancellationError {
                guard turns.last?.id == turn.id else { return }
                pendingHandOff = nil
            } catch {
                guard turns.last?.id == turn.id else { return }
                turns[index].errorMessage = error.localizedDescription
                pendingHandOff = nil
                // A kept Claude Code session that is gone: the next turn starts a new one with the briefing.
                if error.localizedDescription.localizedCaseInsensitiveContains("no conversation found") { keptSession = nil }
                closeExternal()
            }
            guard turns.last?.id == turn.id else { return }
            isRunning = false
            onTurnFinished(turns[index])
            // A program handed the task on through the bridge: the next agent takes it, as after AI Studio's own turn.
            passOn(finished: !Task.isCancelled)
        }
    }

    /// A turn's updates from an agent's program, into turn `index`: its words and thinking, its tool calls, the
    /// tokens it spent, its end. A turn the program took by itself comes the same way.
    func consumeExternal(_ updates: AsyncStream<AgentUpdate>, in index: Int, session: any CodingAgentSession) async {
        guard turns.indices.contains(index), !Task.isCancelled else { return }
        let turnID = turns[index].id
        let spend = externalSpend
        let handle = turns[index].agentID
        var calls: [String: ToolCall] = [:]
        // Claude Code tells a turn's tokens only at its end: its transcript is read as it goes, and the end's
        // total brings only what that didn't count.
        let meterCounted = MeterTally()
        // Held only for the turn: the meter stops at its end.
        let budget = ProviderSettings.turnBudget(for: tokenSettingsID)
        // Over the turn's budget it stops, to go on in the same session when asked: Claude Code's spending
        // as its transcript is read, Codex's as it tells it during the turn, other ACP agents' as guessed.
        let overBudget = { @MainActor [self] (spent: TokenUsage) in
            meterCounted.turn = meterCounted.turn + spent
            guard !meterCounted.stopped, !meterCounted.ended else { return }
            if let reason = taskLimitReason() {
                meterCounted.stopped = true
                meterCounted.limitReason = reason
                holdAutomaticTurns()
                turns[index].errorMessage = reason
                Task {
                    guard !meterCounted.ended else { return }
                    try? await session.cancel()
                }
                return
            }
            guard budget > 0, meterCounted.turn.input + meterCounted.turn.output >= budget else { return }
            meterCounted.stopped = true
            turns[index].stoppedAtBudget = true
            holdAutomaticTurns()
            let limit = budget.formatted()
            record(.text("\n\n" + String(localized: "Stopped at the turn’s budget of \(limit) tokens (Setup → Coding Agents → Tokens). Write “go on” to continue in the same session.") + "\n"), in: index)
            Task {
                guard !meterCounted.ended else { return }
                try? await session.cancel()
            }
        }
        let meter = claudeMeter(session) { [self] spent in
            guard !meterCounted.ended, turns.indices.contains(index), turns[index].id == turnID else { return }
            meterCounted.usage = meterCounted.usage + spent
            turns[index].usage = turns[index].usage + spent
            onUsage(handle, spend.provider, spend.model, spent, false)
            overBudget(spent)
        }
        defer { meterCounted.ended = true; meter?.cancel() }
        for await update in updates {
            guard !Task.isCancelled, turns.indices.contains(index), turns[index].id == turnID else { return }
            switch update {
            case .message(let text):
                record(.text(text), in: index)
            case .thought(let text):
                record(.thinking(text), in: index)
            case .toolDetail(let id, let input, let output, let changes):
                if input == nil, changes.isEmpty, let output,
                   turns[index].transcript.steps.last(where: { $0.id == id })?.state == .running {
                    record(.toolOutput(id: id, text: output), in: index)
                    continue
                }
                flushStream()
                turns[index].transcript.detail(id, input: input, output: output, changes: changes)
            case .tool(let id, let title, let kind, let status):
                if calls[id] == nil {
                    let shown = Self.shownCall(kind: kind, title: title)
                    let call = ToolCall(id: id, name: shown.name, arguments: .object(["name": .string(shown.subject)]))
                    calls[id] = call
                    record(.toolStarted(call), in: index)
                } else if let title, !title.isEmpty, !Self.genericTitles.contains(title), Self.shownCall(kind: kind, title: title).name == (kind ?? "tool") {
                    // The first word is often only "Terminal" or "Read": the command or file comes after.
                    turns[index].transcript.describe(id, as: title)
                }
                if let call = calls[id], status == "completed" || status == "failed" {
                    record(.toolFinished(call, ToolResult("", isError: status == "failed")), in: index)
                }
            case .plan:
                break
            case .background:
                // Work the tool started goes on after the turn; the agent comes back in a turn of its own.
                break
            case .estimated(let step):
                // Claude Code's transcript counts it exactly: the guess is for the other ACP agents.
                guard meter == nil else { break }
                meterCounted.estimate = meterCounted.estimate + step
                turns[index].usage = turns[index].usage + step
                turns[index].estimated = true
                overBudget(step)
            case .usage(let total):
                meter?.cancel()
                // The agent's own count replaces the guess.
                if meterCounted.estimate.input + meterCounted.estimate.output > 0 {
                    turns[index].usage = ClaudeTranscriptMeter.growth(from: meterCounted.estimate, to: turns[index].usage)
                    meterCounted.turn = ClaudeTranscriptMeter.growth(from: meterCounted.estimate, to: meterCounted.turn)
                    meterCounted.estimate = TokenUsage(input: 0, output: 0)
                    turns[index].estimated = false
                }
                let usage = ClaudeTranscriptMeter.growth(from: meterCounted.usage, to: total)
                meterCounted.usage = TokenUsage(input: 0, output: 0)
                turns[index].usage = turns[index].usage + usage
                // Every agent's program counts toward the project's spend: a role on a subscription as its
                // API turns do, Claude Code, Codex and ACP agents under their own names. Left out, their
                // tokens — most of a project's — were in no spend at all.
                onUsage(handle, spend.provider, spend.model, usage, false)
                // Other adapters publish this count with their final result. The next
                // turn sees it, but a completed answer must not become a failed one.
                if session is CodexAppServerSession { overBudget(usage) }
            case .finished(let reason):
                meterCounted.ended = true
                if reason == "end_turn", let limit = meterCounted.limitReason, turns[index].errorMessage == limit {
                    // A normal finish beat the interrupt. Keep the successful answer.
                    turns[index].errorMessage = nil
                }
                // No count of its own came: the guess goes into the project's spend, as it was shown.
                if meterCounted.estimate.input + meterCounted.estimate.output > 0 {
                    onUsage(handle, spend.provider, spend.model, meterCounted.estimate, true)
                    meterCounted.estimate = TokenUsage(input: 0, output: 0)
                }
                lastExternalFinish = meterCounted.stopped ? "budget" : reason
                if reason == "refusal" { record(.refused, in: index) }
                record(.finished([]), in: index)
            }
        }
    }

    /// A warning when the last turn took 80% of the turn's budget or more and wasn't stopped at it; nil otherwise.
    static func nearBudgetNote(last: TokenUsage?, stopped: Bool, budget: Int) -> String? {
        guard budget > 0, !stopped, let last, last.input + last.output >= budget / 5 * 4 else { return nil }
        let took = shortTokens(last.input + last.output), limit = shortTokens(budget)
        return String(localized: "The last turn took \(took) of the turn’s budget of \(limit) tokens: this one may stop at it (Setup → Coding Agents → Tokens).")
    }

    /// The size of the session's conversation when its last turn finished, if it is over the setting's
    /// limit and the turn ended by itself: one stopped, or over its budget, goes on where it was. Read where the
    /// program runs: this Mac, an SSH host, a sandbox.
    private func largeFinishedSession() async -> Int? {
        let limit = ProviderSettings.freshSession(for: tokenSettingsID)
        guard limit > 0, lastExternalFinish == "end_turn", acpResume == nil, claudeResume == nil else { return nil }
        guard (ExternalAgents.shared.cliAgent(for: agent) ?? engineProgram) == .claude else {
            // Codex and the ACP agents tell their conversation's size as they work: Codex its last request's input,
            // an ACP agent its own gauge or a count guessed from what passed.
            guard let external else { return nil }
            return SessionHandover.exceeded(limit: limit, context: await external.contextTokens, lastFinish: lastExternalFinish)
        }
        guard let place = place(), let id = keptSession else { return nil }
        let size: Int?
        if place.host is LocalHost {
            let path = ClaudeTranscriptMeter.path(folder: place.folder, sessionID: id)
            size = await Task.detached { ClaudeTranscriptMeter.lastContext(path: path) }.value
        } else if let file = ClaudeTranscriptMeter.shellPath(folder: place.folder, sessionID: id),
                  let tail = try? await place.host.run("[ -f \(file) ] && tail -n 300 \(file)", in: place.folder, timeout: .seconds(30), limit: 8_000_000) {
            size = ClaudeTranscriptMeter.lastContext(in: Data(tail.output.utf8))
        } else {
            size = nil
        }
        return SessionHandover.exceeded(limit: limit, context: size, lastFinish: lastExternalFinish)
    }

    /// The project's map for the first message: its folders and build files, so the agent needn't look around.
    private func projectMap() async -> String? {
        guard let place = place() else { return nil }
        return await ProjectMap.make(folder: place.folder, host: place.host, taskTitle: taskTitle())
    }

    /// Reads Claude Code's transcript every 15 seconds while a turn runs, handing on what was spent since: on this
    /// Mac from the file, on an SSH host or in a sandbox its new lines with `tail`. Nil for other programs. The
    /// session's id is looked up until it has one (`claude -p` learns it from its first event); the transcript is
    /// read from where it was then, what came before counted already.
    private func claudeMeter(_ session: any CodingAgentSession, spent: @escaping @MainActor (TokenUsage) -> Void) -> Task<Void, Never>? {
        guard (ExternalAgents.shared.cliAgent(for: agent) ?? engineProgram) == .claude, let place = place() else { return nil }
        let folder = place.folder, host = place.host, local = host is LocalHost
        return Task { @MainActor in
            var meter: ClaudeTranscriptMeter?
            var remote: String?
            while !Task.isCancelled {
                if meter == nil {
                    let id: String? = if let acp = session as? ExternalAgentSession { await acp.sessionID }
                        else if let cli = session as? ClaudeCodeSession { await cli.sessionID } else { nil }
                    if let id, local {
                        meter = ClaudeTranscriptMeter(folder: folder, sessionID: id)
                    } else if let id, let file = ClaudeTranscriptMeter.shellPath(folder: folder, sessionID: id) {
                        let counted = try? await host.run("[ -f \(file) ] && wc -l < \(file) || echo 0", in: folder, timeout: .seconds(30))
                        if let lines = counted.flatMap({ Int($0.output.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
                            meter = ClaudeTranscriptMeter(lines: lines)
                            remote = file
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(15))
                if Task.isCancelled { return }
                guard var reading = meter else { continue }
                let used: TokenUsage
                if let remote {
                    guard let text = try? await host.run("[ -f \(remote) ] && tail -n +\(reading.linesRead + 1) \(remote) | head -n 4000; echo @@END",
                                                         in: folder, timeout: .seconds(30), limit: 8_000_000) else { continue }
                    used = reading.consume(lines: text.output)
                } else {
                    let start = reading
                    let read = await Task.detached { () -> (ClaudeTranscriptMeter, TokenUsage) in
                        var reading = start
                        let usage = reading.read()
                        return (reading, usage)
                    }.value
                    reading = read.0
                    used = read.1
                }
                if Task.isCancelled { return }
                meter = reading
                if used.input > 0 || used.output > 0 { spent(used) }
            }
        }
    }

    /// A shell line printing `yes` where the program is, looked for as it is started: on the PATH, where its
    /// installer puts it, in an editor's extension.
    static func presence(of agent: CLIAgent) -> String {
        agent.presence
    }

    /// A command-line agent where the project runs: started once, kept between turns.
    private var codexOptions: (model: String?, effort: String?) {
        if engineProgram == .codex {
            let rules = policy(agent)
            return (rules.model == SubscriptionBackend.defaultModel || rules.model.isEmpty ? nil : rules.model, engineEffort(rules))
        }
        func setting(_ id: String) -> String? {
            let value = UserDefaults.standard.string(forKey: Self.optionKey(agent: "codex", option: id))?
                .trimmingCharacters(in: .whitespaces) ?? ""
            return value.isEmpty ? nil : value
        }
        return (setting("model"), setting("effort"))
    }

    func cliSession(_ agent: CLIAgent, turn index: Int) async throws -> any CodingAgentSession {
        if let external { return external }
        let place = try await cliPlace(agent) { [weak self] note in
            guard let self, self.turns.indices.contains(index) else { return }
            self.record(.text(note + "\n"), in: index)
        }
        let found = try await place.host.run(Self.presence(of: agent), in: place.folder, timeout: .seconds(60))
        guard found.output.contains("yes") else {
            if place.host is LocalHost {
                throw HostFailure(String(localized: "\(agent.name) isn’t on this Mac. Install it with the button under the message field, then sign in to it."))
            }
            throw HostFailure(String(localized: "\(agent.name) isn’t on this host. It comes with Docker Sandbox projects; elsewhere install it yourself — AI Studio doesn’t install agents."))
        }
        if turns.indices.contains(index) { turns[index].transcript = RunTranscript() }
        if let command = agent.acpCommand(freely: place.freely) {
            return try await acpSession(agent, command: command, place: place)
        }
        var token: String?
        if agent == .claude, place.host is SandboxHost, await DockerSandboxes.hasClaudeToken() {
            token = DockerSandboxes.claudeTokenPlaceholder
        }
        var model: String?, effort: String?
        if agent == .claude, engineProgram != nil {
            // A role on Claude's subscription: the model and effort its engine names.
            let rules = policy(self.agent)
            model = rules.model == SubscriptionBackend.defaultModel ? nil : rules.model
            // Nothing chosen anywhere: @dev works at medium — its long runs' thinking and answers were a good part
            // of what a task spent (the user, 2026-12-14); its effort set anywhere goes before it.
            effort = engineEffort(rules)
        } else if agent == .claude {
            // `claude -p` lists nothing itself: its model and effort are offered as an ACP agent's would be.
            model = UserDefaults.standard.string(forKey: Self.sandboxOptionKey(agent: self.agent.id, option: ClaudeCodeSession.modelOption))
            effort = UserDefaults.standard.string(forKey: Self.sandboxOptionKey(agent: self.agent.id, option: ClaudeCodeSession.effortOption))
            agentOptions = Self.claudeOptions(model: model, effort: effort)
        } else if agent == .codex {
            (model, effort) = codexOptions
        }
        let resume = claudeResume ?? keptSession
        claudeResume = nil
        // Going on with its session, it has the briefing and everything it found already.
        if resume != nil { externalAsked = true }
        return try agent.session(on: place.host, in: place.folder, freely: place.freely, claudeToken: token,
                                 model: model, effort: effort, resume: resume, ultracode: agent == .claude && ProviderSettings.ultracode(for: self.agent.id),
                                 tools: await studioTools(on: place.host),
                                 subagentModel: agent == .claude ? ProviderSettings.subagentModel(for: .claudeSubscription) : nil,
                                 compactWindow: ProviderSettings.compactWindow)
    }


    /// A new ACP session, or the one Stop closed taken up again; a new one when it can't be.
    func begin(_ session: ExternalAgentSession, tools: StudioToolsServer?) async throws {
        let mcp = tools?.acp ?? .array([])
        // Stop's session, else the one this conversation last had — before AI Studio was relaunched, or a turn failed.
        if let id = acpResume ?? keptSession {
            acpResume = nil
            if await session.canContinue, (try? await session.continueSession(id, mcpServers: mcp, meta: tools?.acpMeta ?? ClaudeReadGuard.acpMeta)) != nil {
                externalAsked = true
                keptSession = id
                return
            }
            // Not taken up: the role and the briefing go again with the next message.
            keptSession = nil
            externalAsked = false
        }
        try await session.startSession(mcpServers: mcp, meta: tools?.acpMeta ?? ClaudeReadGuard.acpMeta)
        keptSession = await session.sessionID
    }

    private static let keptSessionsDefaults = "ExternalAgentSessions"

    /// The external agent's session this conversation last had, kept across launches: going on with it, the agent
    /// still has what it read and found, where a new one gets only the briefing's summary and looks it all up again.
    var keptSession: String? {
        get {
            guard let slot = keptSessionSlot else { return nil }
            return (UserDefaults.standard.dictionary(forKey: Self.keptSessionsDefaults) as? [String: String])?[slot]
        }
        set {
            guard let slot = keptSessionSlot else { return }
            var all = UserDefaults.standard.dictionary(forKey: Self.keptSessionsDefaults) as? [String: String] ?? [:]
            all[slot] = newValue
            UserDefaults.standard.set(all, forKey: Self.keptSessionsDefaults)
        }
    }

    /// The conversation, the agent in it and the program it runs on: each agent its own session, and a switch
    /// to another program never hands it the old one's session id.
    private var keptSessionSlot: String? {
        guard let key = keptSessionsKey else { return nil }
        let program = ExternalAgents.shared.cliAgent(for: agent) ?? sessionProgramPin ?? engineProgram
        return program.map { "\(key)|\(agent.id)|\($0.name)" } ?? "\(key)|\(agent.id)"
    }

    /// Claude Code's choices, named in the user's language.
    static func claudeOptions(model: String?, effort: String?) -> [AgentConfigOption] {
        ClaudeCodeSession.options(model: model, effort: effort).map { option in
            AgentConfigOption(
                id: option.id,
                name: option.id == ClaudeCodeSession.modelOption ? String(localized: "Model") : String(localized: "Effort"),
                category: option.category, currentValue: option.currentValue,
                choices: option.choices.map { choice in
                    choice.value == ClaudeCodeSession.defaultChoice
                        ? AgentConfigOption.Choice(value: choice.value, name: String(localized: "Claude’s Default")) : choice
                })
        }
    }

    /// OpenCode, Kiro or Cursor from its sbx kit, over its own ACP mode: in its sandbox it acts freely,
    /// so what it asks is allowed; elsewhere it asks the user as an external agent does.
    func acpSession(_ agent: CLIAgent, command: String, place: (host: any ProjectHost, folder: String, freely: Bool)) async throws -> any CodingAgentSession {
        let handle = self.agent.id
        let freely = place.freely
        let isolated = agent.found(running: command, isolated: true)
        let session = try ExternalAgentSession(name: agent.name, launch: place.host.launch(isolated, in: place.folder), host: place.host, folder: place.folder) { [weak self] request in
            if freely { return (request.options.first { $0.kind == "allow_once" } ?? request.options.first { $0.kind.hasPrefix("allow") })?.id }
            return await self?.decideExternal(request, handle: handle)
        }
        await session.setProgram(agent.program)
        do {
            try await session.connect()
            let tools = await studioTools(on: place.host)
            try await begin(session, tools: tools)
        } catch {
            if error is CancellationError { await session.close(); throw error }
            // The ways to log in are the agent's own, from what it reported; its standard error says why it refused.
            let detail = await session.explained(error)
            let written = await session.standardError()
            await session.close()
            if let remote = error as? ACPConnection.RemoteError, remote.needsAuthentication {
                let how = agent.service == nil
                    ? String(localized: "\(agent.name) needs you to log in: \(detail)")
                    : String(localized: "\(agent.name) needs you to log in: open Agents and log it in for sandboxes.") + (written.isEmpty ? "" : "\n" + written)
                throw HostFailure(how)
            }
            throw HostFailure(detail)
        }
        await adopt(session)
        external = session
        externalAgentID = handle
        return session
    }

    func externalSession(_ agent: ExternalAgent, turn index: Int) async throws -> any CodingAgentSession {
        if let external { return external }
        guard let place = place() else { throw HostFailure(String(localized: "External agents work in a project.")) }
        let handle = self.agent.id
        // Downloading and starting it shows in the turn, not as thinking.
        let session = try await ExternalAgents.shared.start(agent, on: place.host, in: place.folder, progress: { [weak self] note in
            guard let self, self.turns.indices.contains(index) else { return }
            // One line that changes — "Downloading Codex: 120 MB…" every two seconds — not a line each time.
            self.flushStream()
            self.turns[index].transcript = RunTranscript()
            self.turns[index].transcript.apply(.text(note))
        }) { [weak self] request in
            await self?.decideExternal(request, handle: handle)
        }
        if turns.indices.contains(index) { turns[index].transcript = RunTranscript() }
        do {
            let tools = await studioTools(on: place.host)
            try await begin(session, tools: tools)
        } catch {
            if error is CancellationError { await session.close(); throw error }
            // The ways to log in are the agent's own, from what it reported; its standard error says why it refused.
            let detail = await session.explained(error)
            await session.close()
            if let remote = error as? ACPConnection.RemoteError, remote.needsAuthentication {
                throw HostFailure(String(localized: "\(agent.name) needs you to log in: \(detail)"))
            }
            throw error
        }
        await adopt(session)
        external = session
        externalAgentID = handle
        return session
    }

    /// Codex through its own app-server where the project runs: it asks before it runs or changes anything, as the
    /// ACP agents do. Logged in on its host already, or here with the OpenAI key given for it.
    func codexSession(_ place: (host: any ProjectHost, folder: String), turn index: Int) async throws -> any CodingAgentSession {
        if let external { return external }
        let handle = self.agent.id
        let session = try await ExternalAgents.shared.startCodex(on: place.host, in: place.folder, tools: await studioTools(on: place.host), progress: { [weak self] note in
            guard let self, self.turns.indices.contains(index) else { return }
            self.record(.text(note + "\n"), in: index)
        }) { [weak self] request in
            await self?.decideExternal(request, handle: handle)
        }
        do {
            let options = codexOptions
            await session.configureCoding(model: options.model, effort: options.effort)
            if try await !session.isLoggedIn() {
                guard place.host is LocalHost, let key = ExternalAgents.shared.codexKey else {
                    throw HostFailure(String(localized: "Codex needs you to log in: run codex login where the project is, or on this Mac give it an OpenAI key in Agents."))
                }
                try await session.logIn(apiKey: key)
            }
            // The thread this conversation had with Codex goes on — after another agent's turn, a relaunch or a
            // failed turn — so the briefing isn't sent and read again; a new one when Codex no longer has it.
            var resumed = false
            if let kept = keptSession {
                do {
                    try await session.resumeSession(kept)
                    resumed = true
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError || CodexAppServerSession.routingFailed(error) { throw error }
                }
            }
            if resumed {
                externalAsked = true
            } else {
                try await session.startSession()
                externalAsked = false
                keptSession = await session.thread
            }
        } catch {
            await session.close()
            if CodexAppServerSession.routingFailed(error), turns.indices.contains(index) {
                turns[index].transcript = RunTranscript()
            }
            throw error
        }
        if turns.indices.contains(index) { turns[index].transcript = RunTranscript() }
        external = session
        externalAgentID = handle
        return session
    }

    /// The approval bar for an external agent's request; "for this agent" picks its always-allow option.
    func decideExternal(_ request: AgentPermissionRequest, handle: String) async -> String? {
        let name = "\(handle).\(request.kind ?? "act")"
        let spec = ToolSpec(name: name, description: request.title, risk: AgentPermissionPolicy.risk(ofACPKind: request.kind))
        // The agent's input is JSON: its command, file or what it says it does, shown and judged as such.
        let input = try? JSONValue(json: Data(request.detail.utf8))
        let command = input?["command"]?.stringValue ?? input?["file_path"]?.stringValue ?? request.detail
        var arguments: [String: JSONValue] = ["name": .string(request.title), "command": .string(command)]
        if let description = input?["description"]?.stringValue { arguments["text"] = .string(description) }
        let call = ToolCall(id: UUID().uuidString, name: name, arguments: .object(arguments))
        let allowOnce = request.options.first { $0.kind == "allow_once" } ?? request.options.first { $0.kind.hasPrefix("allow") }
        let allowAlways = request.options.first { $0.kind == "allow_always" }
        if request.kind == "switch_mode" { return await approvePlan(request, handle: handle) }
        // AI Studio's own tools are judged where they run, on the bridge.
        if request.callsAIStudio, let allowOnce { return allowOnce.id }
        // A command is judged as the shell's is.
        let judged = request.kind == "execute" ? ToolCall(id: call.id, name: "shell", arguments: .object(["command": .string(command)])) : call
        let checked = request.kind == "execute" ? ToolSpec(name: "shell", description: request.title, risk: .external, alwaysAsks: true) : spec
        if let result = await restrictedDecision(judged, spec: checked, handle: handle) {
            return result == .allow ? request.options.first { $0.kind == "allow_once" }?.id : nil
        }
        switch mode.verdict(for: judged, spec: checked) {
        case .allow: return allowOnce?.id
        case .refuse: return nil
        case .ask: break
        }
        if AgentGrants.tools(for: handle).contains(name) { return (allowAlways ?? allowOnce)?.id }
        let decision = await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation, requester: handle))
        }
        guard decision == .allow else { return nil }
        return (AgentGrants.tools(for: handle).contains(name) ? (allowAlways ?? allowOnce) : allowOnce)?.id
    }

    /// Titles an agent gives a tool call before it says what the call does.
    static let genericTitles: Set<String> = ["Terminal", "Read", "Write", "Edit", "Preparing file…", "Search", "Fetch"]

    /// A program's tool call as the chat names it: an MCP tool by its own name — `app_windows`, not “other
    /// ai-studio.app_windows” (an audit, 2026-12-16) — with its server, other than AI Studio's own, as the subject.
    static func shownCall(kind: String?, title: String?) -> (name: String, subject: String) {
        let title = title ?? ""
        if kind == nil || kind == "other" {
            var parts: [Substring] = []
            if title.hasPrefix("mcp__") {
                parts = title.dropFirst(5).split(separator: "__", maxSplits: 1, omittingEmptySubsequences: false).map { $0 }
            } else if !title.contains(" "), title.split(separator: ".").count == 2 {
                parts = title.split(separator: ".")
            }
            if parts.count == 2, !parts[1].isEmpty {
                let server = String(parts[0])
                return (String(parts[1]), server == "ai-studio" ? "" : server)
            }
        }
        return (kind ?? "tool", title)
    }

    /// A deleted conversation has no next turn. Also close a program still starting when it was removed.
    func discardConversation() {
        let starting = preparing
        let running = task
        starting?.cancel()
        pendingInterjections.removeAll()
        queued.removeAll()
        stop()
        closeExternal()
        Task {
            await starting?.value
            await running?.value
            closeExternal()
        }
    }

    /// Keep unsent messages for explicit resumption. Ending a turn normally drains the queue.
    func stopByUser() {
        holdAutomaticTurns()
        stop()
    }

    func holdAutomaticTurns() {
        // A report or rejected interjection can arrive after an initially empty queue was stopped.
        queuePaused = true
        pendingHandOff = nil
    }

    /// Stops the agent's run; what it said so far stays. An external agent that hasn't ended its turn a few seconds
    /// after being asked to is closed, so the next question starts it again instead of waiting behind it.
    func stop() {
        if let claude = external as? ClaudeCodeSession {
            // Claude Code's interrupt ends the turn and its foreground command, but a command it started in the
            // background lives as long as the process: Stop closes it all. The next message resumes the conversation.
            Task {
                try? await claude.cancel()
                try? await Task.sleep(for: .milliseconds(500))
                let id = await claude.sessionID
                // A turn it took by itself after the stop — a message it had already read, its background work
                // back — goes too.
                guard self.external === claude, !self.isRunning || self.turns.last?.unprompted == true else { return }
                let options = self.agentOptions
                self.claudeResume = id
                self.closeExternal()
                // The model and effort menu stays; the next session starts with them.
                self.agentOptions = options
            }
        } else if let acp = external as? ExternalAgentSession {
            // The same for an ACP agent that can take its session up again: closed whole, commands it left running
            // with it; the next message continues the session. One that can't is closed only if it doesn't stop.
            Task {
                try? await acp.cancel()
                try? await Task.sleep(for: .milliseconds(500))
                guard self.external === acp, !self.isRunning || self.turns.last?.unprompted == true else { return }
                if await acp.canContinue, let id = await acp.sessionID {
                    let options = self.agentOptions
                    self.acpResume = id
                    self.closeExternal()
                    self.agentOptions = options
                } else {
                    try? await Task.sleep(for: .milliseconds(4_500))
                    // Its subagents and workflows run on in the program: closed with it.
                    if self.external === acp, self.externalTurnOpen || self.worksInBackground, !self.isRunning { self.closeExternal() }
                }
            }
        } else if let external {
            let stopping = external
            Task {
                try? await stopping.cancel()
                try? await Task.sleep(for: .seconds(5))
                if self.external === stopping, self.externalTurnOpen || self.worksInBackground, !self.isRunning { self.closeExternal() }
            }
        }
        stops += 1
        preparing?.cancel()
        if pauseRequested { toggleStepPause() }
        runtimeTurnOpen = false
        task?.cancel()
        task = nil
        // The turn ends here, not when the agent says so: its running steps show as stopped, not spinning on.
        if let index = turns.indices.last, !turns[index].transcript.isFinished {
            record(.finished([]), in: index)
        }
        // Not running first, so the denied request doesn't read as the agent going on.
        isRunning = false
        while approval != nil { resolve(.deny) }
    }


    func queue(_ request: Approval) {
        if approval == nil { approval = request } else { waitingApprovals.append(request) }
    }

    func resolve(_ choice: Choice) {
        guard let approval else { return }
        self.approval = waitingApprovals.isEmpty ? nil : waitingApprovals.removeFirst()
        approval.reply.resume(returning: AgentPermissionPolicy.resolve(choice, spec: approval.spec, requester: approval.requester))
        if choice == .everything {
            mode = .auto
            return
        }
        // What waits and is now allowed — the same tool for this agent, or everything — goes on without asking.
        guard choice != .deny, let next = self.approval, !next.requiresExplicitChoice, next.spec.canBeGranted, !next.spec.name.hasPrefix("ask_agent.@") else { return }
        if (!next.spec.alwaysAsks && mode.verdict(for: next.call, spec: next.spec) == .allow) || AgentGrants.tools(for: next.requester).contains(next.spec.name) { resolve(.once) }
    }

    /// Stops the run and forgets the conversation.
    func reset() {
        stop()
        messages = []
        turns = []
        keptSession = nil
        closeExternal()
    }

    /// `evenIfAllowed` asks whatever the mode but Auto: a paid call costs money, and only Auto, where the user chose
    /// to be asked nothing, makes it unasked (within its daily limit).
    private func restrictedDecision(_ call: ToolCall, spec: ToolSpec, handle: String) async -> PermissionDecision? {
        let projectID: UUID? = if case .project(let id) = scope { id } else { nil }
        let rule = AgentAction.restriction(for: spec, handle: handle, project: projectID, environment: permissionEnvironment())
        switch AgentPermissionPolicy.restriction(rule, mode: mode, call: call, spec: spec, unattended: isAutomationTurn) {
        case nil: return nil
        case .refuse(let reason): return .refuse(reason)
        case .ask: break
        case .allow: return .allow
        }
        let once = ToolSpec(name: spec.name, description: spec.description, inputSchema: spec.inputSchema,
                            risk: spec.risk, alwaysAsks: true)
        return await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: once, reply: continuation, requester: handle, requiresExplicitChoice: true))
        }
    }

    func decide(_ call: ToolCall, spec: ToolSpec, evenIfAllowed: Bool = false, actingAs: String? = nil) async -> PermissionDecision {
        let handle = actingAs ?? agent.id
        if let decision = await restrictedDecision(call, spec: spec, handle: handle) { return decision }
        switch AgentPermissionPolicy.verdict(mode: mode, call: call, spec: spec,
                                             granted: AgentGrants.tools(for: handle).contains(spec.name), evenIfAllowed: evenIfAllowed) {
        case .allow: return .allow
        case .refuse(let reason): return .refuse(reason)
        case .ask: break
        }
        return await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation, requester: handle))
        }
    }

    /// The agent asks to leave its plan mode with a plan: the user's to approve, in every mode but Auto. Approved,
    /// the conversation goes on in Accept edits — or Auto, if chosen — and the agent leaves its plan mode for the
    /// matching one; refused, it keeps planning.
    func approvePlan(_ request: AgentPermissionRequest, handle: String) async -> String? {
        let detail = try? JSONValue(json: Data(request.detail.utf8))
        let plan = detail?["plan"]?.stringValue ?? request.detail
        let name = "\(handle).switch_mode"
        let call = ToolCall(id: UUID().uuidString, name: name, arguments: .object(["plan": .string(plan)]))
        let spec = ToolSpec(name: name, description: request.title, risk: .write, alwaysAsks: true)
        // In Auto nothing asks, the agent's own plan mode left behind either (the user, 2026-12-16).
        let decision: PermissionDecision = mode == .auto ? .allow : await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation, requester: handle))
        }
        guard decision == .allow else { return request.options.first { $0.kind.hasPrefix("reject") }?.id }
        let auto = mode == .auto
        // Set here, and on the agent once it has left its plan mode: before, leaving would undo it.
        if !auto { chosenMode = .acceptEdits }
        modeAfterPlan = true
        let allowing = request.options.filter { $0.kind.hasPrefix("allow") }
        let wanted = auto ? allowing.first { $0.id.contains("auto") } : allowing.first { $0.kind == "allow_once" }
        return (wanted ?? allowing.first)?.id
    }
}

/// What a turn's transcript reading has counted so far, kept between its readings and the turn's end.
@MainActor
private final class MeterTally {
    var limitReason: String?
    var ended = false
    var usage = TokenUsage(input: 0, output: 0)
    /// What an ACP agent's turn was guessed to take, until the agent tells its own count.
    var estimate = TokenUsage(input: 0, output: 0)
    /// All the turn has spent so far, whoever told it: held against the turn's budget.
    var turn = TokenUsage(input: 0, output: 0)
    /// Stopped over the turn's budget.
    var stopped = false
}
