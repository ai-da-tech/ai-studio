import AgentClients
import AgentKit
import Containers
import BuiltinTools
import Environments
import Foundation
import Observation
import Orchestration
import Store

/// A project's conversation with its agents: runs the chosen agent, keeps every turn for display,
/// and holds the approval the agent is waiting for.
@MainActor
@Observable
final class AgentSession {
    /// A tool call waiting for the user.
    struct Approval: Identifiable {
        let id = UUID()
        let call: ToolCall
        let spec: ToolSpec
        fileprivate let reply: CheckedContinuation<PermissionDecision, Never>
    }

    enum Choice {
        case once
        /// Every later call of this tool by this agent runs without asking, until revoked in Settings.
        case forAgent
        /// This one runs, and the conversation switches to Auto, which asks only before what could do harm.
        case everything
        case deny
    }

    /// One question and how the agent answered it.
    struct Turn: Identifiable {
        let id = UUID()
        let agentID: String
        let question: String
        /// The files given with the question, as copied into AI Studio's attachments.
        var files: [URL] = []
        var transcript = RunTranscript()
        var errorMessage: String?
        /// What answered: the provider or program, the model, the effort.
        var engine: String?
        /// The tokens the turn took, its teammates' and subagents' with it, as far as the engine says.
        var usage = TokenUsage(input: 0, output: 0)
    }

    /// Where the project is and how to work there, for the agent's instructions; nil outside projects.
    var workplace: () -> String? = { nil }
    /// The project's instructions for agents (its repositories' `AGENTS.md`), read once per conversation.
    var instructions: () async -> String? = { nil }
    /// The project's rules for one agent, by its handle (Edit Project → Rules); nil when it has none.
    var roleRules: (String) -> String? = { _ in nil }
    /// The agents this one may ask with `ask_agent`, besides itself; the built-in ones only.
    var consultants: () -> [AgentProfile] = { [] }
    /// Each model turn's tokens, for spend: who, on which provider and model.
    var onUsage: (_ agentID: String, _ provider: ProviderKind, _ model: String, _ usage: TokenUsage) -> Void = { _, _, _, _ in }
    /// How each agent runs here before this conversation's own choice: model, tools, whether it consults and pays.
    var basePolicy: (AgentProfile) -> AgentPolicy = { AgentPolicy.standard($0) }
    /// The engine this conversation chose for an agent, over the project's and the agent's own, by agent.
    private(set) var chatEngines: [String: AgentEngine] = [:]
    /// The project's engine for a built-in agent, and setting it; nil outside projects.
    var projectEngine: ((String) -> AgentEngine?)?
    var setProjectEngine: ((AgentEngine?, String) -> Void)?
    /// The project's name, for where a setting comes from; nil outside projects.
    var projectName: String?
    /// Whether the agents' programs run on this Mac, so what is installed here tells whether they can.
    var runsOnThisMac = true

    /// How the agent runs here: its engine from this conversation, the project, its own or Settings; its tools,
    /// whether it consults and pays.
    func policy(_ agent: AgentProfile) -> AgentPolicy { basePolicy(agent).applying(chatEngines[agent.id]) }

    /// What a level holds for the current agent: this chat's, the project's (a team member's own), the agent's own.
    func engine(at level: EngineSource) -> AgentEngine {
        let id = agent.id
        switch level {
        case .chat: return chatEngines[id] ?? AgentEngine()
        case .project:
            if let member = teamMember?(id) { return AgentEngine(provider: member.provider, model: member.model, effort: member.effort ?? "") }
            return projectEngine?(id) ?? AgentEngine()
        case .agent, .common:
            let defaults = UserDefaults.standard
            return AgentEngine(provider: defaults.string(forKey: ProviderSettings.agentProviderKey(id)) ?? "",
                               model: defaults.string(forKey: ProviderSettings.agentModelKey(id)) ?? "",
                               effort: defaults.string(forKey: ProviderSettings.agentEffortKey(id)) ?? "")
        }
    }

    /// Keeps an engine at a level for the current agent; an empty one takes the level's choice away.
    func saveEngine(_ engine: AgentEngine, at level: EngineSource) {
        let id = agent.id
        switch level {
        case .chat: setChatEngine(engine, for: id)
        case .project:
            if var member = teamMember?(id) {
                member.provider = engine.provider
                member.model = engine.model
                member.effort = engine.effort.isEmpty ? nil : engine.effort
                setTeamMember?(member)
            } else {
                setProjectEngine?(engine, id)
            }
        case .agent, .common:
            let defaults = UserDefaults.standard
            defaults.set(engine.provider, forKey: ProviderSettings.agentProviderKey(id))
            defaults.set(engine.model, forKey: ProviderSettings.agentModelKey(id))
            defaults.set(engine.effort, forKey: ProviderSettings.agentEffortKey(id))
        }
    }

    /// Sets this conversation's engine for an agent; nil, or an empty one, leaves it to the levels below.
    func setChatEngine(_ engine: AgentEngine?, for agentID: String) {
        chatEngines[agentID] = engine.flatMap { $0.isEmpty ? nil : $0 }
        // A running command-line agent took its model when it started: the next turn starts it with the new one.
        if agentID == agent.id, !isRunning, engineProgram != nil, external != nil { closeExternal() }
    }
    /// A project team's member by handle, and saving one changed in the chat's menu; nil outside a project's team.
    var teamMember: ((String) -> ProjectAgent?)?
    var setTeamMember: ((ProjectAgent) -> Void)?
    /// Passes the conversation to another agent with a note, after an agent's `hand_off`; by default the next
    /// agent just takes the next turn here. A task records it in its history instead.
    var onHandOff: ((AgentProfile, String) -> Void)?
    /// A hand-off asked for during the running turn.
    private var pendingHandOff: (agent: String, note: String)?
    /// Hand-offs in a row since the user last wrote, to stop agents passing it round for ever.
    private var handOffsInARow = 0
    static let handOffLimit = 6
    /// The agent's tools before any of its own: the built-in ones, or those of the project's host.
    var baseTools: () -> [any Tool] = { BuiltinTools.all() }
    /// Who answers the next question; another agent starts in its own mode.
    var agent: AgentProfile {
        didSet { if oldValue.id != agent.id { chosenMode = nil } }
    }
    /// The mode picked for this conversation; nil while it is the agent's own.
    private var chosenMode: AgentMode?
    /// How freely the agent acts here: Manual, Accept edits, Plan or Auto. Switched with ⇧Tab under the message field.
    var mode: AgentMode {
        get { chosenMode ?? defaultMode }
        set {
            chosenMode = newValue
            applyModeToExternal()
            // What waits and the new mode allows goes on; what it refuses is refused.
            while let waiting = approval {
                switch newValue.verdict(for: waiting.call, spec: waiting.spec) {
                case .allow where !waiting.spec.name.hasPrefix("ask_agent.@"): resolve(.once)
                case .refuse: resolve(.deny)
                default: return
                }
            }
        }
    }
    /// The mode the agent starts in here: a project team member's own, else its role's.
    var defaultMode: AgentMode {
        if let member = teamMember?(agent.id) {
            // A team's lead plans first, as @lead does; the others act as their roles do.
            if let mode = member.mode.flatMap(AgentMode.init(rawValue:)) { return mode }
            if member.isCoordinator, !AgentModes.shared.isChosen(agent.id) { return .plan }
        }
        return AgentModes.shared.mode(for: agent.id, in: scope)
    }

    /// Makes the conversation's mode the one the agent starts in: in the team's settings for a team member.
    func makeModeDefault() {
        if var member = teamMember?(agent.id) {
            member.mode = mode.rawValue
            setTeamMember?(member)
        } else {
            AgentModes.shared.set(mode == AgentMode.suggested(for: agent.id) ? nil : mode, for: agent.id)
        }
    }

    /// The mode the last question was asked in, so leaving Plan tells the agent to go ahead.
    private var lastMode: AgentMode?
    /// What the agent should know before its first question in this conversation, such as a task's history;
    /// added to its instructions.
    var briefing: () -> String? = { nil }
    /// Tools an agent gets besides the built-in ones, such as `@lead`'s task tools.
    var extraTools: (AgentProfile) -> [any Tool] = { _ in [] }
    /// The project's host and main folder, where an external agent runs; nil outside projects.
    var place: () -> (host: any ProjectHost, folder: String)? = { nil }
    /// Where a command-line agent runs: its own sandbox in a sandbox project (made if missing), or the
    /// project's host; and whether it may act freely there.
    var cliPlace: (CLIAgent, @escaping @MainActor (String) -> Void) async throws -> (host: any ProjectHost, folder: String, freely: Bool) = { _, _ in
        throw HostFailure(String(localized: "External agents work in a project."))
    }
    /// Called when a turn ends — answered, failed or stopped — so it can be kept.
    var onTurnFinished: (Turn) -> Void = { _ in }
    private(set) var turns: [Turn] = []
    /// The subagents the agent started and the colleagues it asked in this conversation, for the agent map.
    private(set) var helpers: [AgentHelper] = []
    private(set) var isRunning = false
    private(set) var approval: Approval? {
        didSet { if (oldValue == nil) != (approval == nil) { onApprovalChanged(approval != nil) } }
    }
    /// Where this conversation's permissions are set: its project, or the chats.
    var scope = AgentModes.Scope.chats
    /// Called when the agent starts or stops waiting for the user's answer, whether or not anyone looks.
    var onApprovalChanged: (Bool) -> Void = { _ in }
    /// The conversation so far as the model sees it, so a follow-up continues it.
    private var messages: [ModelMessage] = []
    /// Bumped when the conversation starts over, so a stopped turn finishing late leaves the new one alone.
    private var conversationGeneration = 0
    /// Who answered last in this conversation, so the next agent learns the earlier answers weren't its own.
    private var lastAnswering: String?
    /// The instructions as read for this conversation; nil until its first question.
    private var loadedInstructions: String??
    /// The skills found for this conversation's agent, once for each agent that answers.
    private var loadedSkills: (agent: String, book: SkillBook)?
    /// The skills a role has: this Mac's and a project's in its repositories, as the project's settings for that
    /// role give them — all, the picked ones, none, and its own.
    var skills: (_ agent: String) async -> [Skill] = { _ in await Skills.onMac() }
    /// Whether the project sets a role's skills; then an agent's own program — Claude Code, Codex — is given them too,
    /// over the tool bridge, in place of only its own.
    var setsSkills: (_ agent: String) -> Bool = { _ in false }

    /// The answering agent's skills, found the first time it answers in this conversation.
    private func skillBook() async -> SkillBook {
        let handle = agent.id
        if let loadedSkills, loadedSkills.agent == handle { return loadedSkills.book }
        let generation = conversationGeneration
        let book = SkillBook(await skills(handle))
        if generation == conversationGeneration, agent.id == handle { loadedSkills = (handle, book) }
        return book
    }

    /// What an agent's own program is told of its role's skills, when the project sets them.
    private func engineSkills() async -> String? {
        guard setsSkills(agent.id) else { return nil }
        let book = await skillBook()
        guard let list = book.prompt() else {
            return "As @\(agent.id) in this project you have no skills: don't use your program's own skills."
        }
        return list + "\nuse_skill is one of AI Studio's tools. These are this role's skills in this project: of your program's own skills, use none that aren't listed here."
    }
    /// The project's commands around tool calls; none outside projects.
    var hooks: () -> (any ToolHooks)? = { nil }
    /// Keeps the project's files as they are, to bring back later; awaited before each turn starts.
    var checkpoint: () async -> Void = {}
    private var task: Task<Void, Never>?
    /// The external agent's ACP session, kept between turns so it remembers them.
    private var external: (any CodingAgentSession)?
    private var externalAgentID: String?
    /// Whether the external session has had a question yet.
    private var externalAsked = false
    /// Whether the external agent's turn is still going: the stream of its updates hasn't ended.
    private var externalTurnOpen = false
    /// What the external agent lets the user choose for its session — model, mode, thinking — once it has started.
    private(set) var agentOptions: [AgentConfigOption] = [] {
        didSet {
            guard modeAfterPlan, let current = agentOptions.first(where: { $0.category == "mode" || $0.id == AgentConfigOption.modesID })?.currentValue,
                  !AgentMode.plan.agentNames.contains(current) else { return }
            modeAfterPlan = false
            applyModeToExternal()
        }
    }
    /// An approved plan's mode waits for the agent to leave its own plan mode.
    private var modeAfterPlan = false

    /// The Docker Engine's tools while AI Studio's engine runs: containers, logs, start and stop, exec.
    private var dockerTools: [any Tool] {
        let service = ContainerService.shared
        guard service.state == .running else { return [] }
        return DockerTools(api: DockerAPI(socket: service.engine.socket)).tools
    }

    /// The agent's memory here: the notes for everywhere and, in a project, the project's.
    private func memory(for agent: AgentProfile) -> AgentMemory? {
        guard let store = MemoryBook.store else { return nil }
        let project: UUID? = if case .project(let id) = scope { id } else { nil }
        return AgentMemory(store: store, projectID: project, agentID: agent.id)
    }

    init(agent: AgentProfile = .general) {
        self.agent = agent
    }

    /// `byAgent` when another agent's `hand_off` asks, so hand-offs in a row are counted until the user writes.
    /// `files` are copied into AI Studio's attachments first, so the turn keeps them as they were.
    func ask(_ question: String, files: [URL] = [], byAgent: Bool = false) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning, !question.isEmpty || !files.isEmpty else { return }
        if !byAgent { handOffsInARow = 0 }
        var files = files
        if !files.isEmpty {
            let folder = UUID()
            TaskAttachments.set(files, of: folder)
            files = TaskAttachments.files(of: folder)
        }
        if let start = externalStart(turn: turns.count) {
            askExternal(question, files: files, start: start)
            return
        }
        var turn = Turn(agentID: agent.id, question: question, files: files)
        let rules = policy(agent)
        let (provider, model) = (rules.provider, rules.model)
        // The models on this Mac take no key: the Keychain isn't asked for one.
        let apiKey = provider.isOnThisMac ? nil : try? provider.keychain.read()
        if provider.needsKey, (apiKey ?? "").isEmpty {
            turn.errorMessage = String(localized: "Add an API key for \(provider.title) in Settings → Providers, or pick another provider there.")
            turns.append(turn)
            return
        }
        var profile = agent
        ProviderSettings.configure(&profile, provider: provider, model: model, effort: rules.effort)
        if let workplace = workplace() {
            profile.systemPrompt += "\n\n" + workplace
        }
        if let own = roleRules(agent.id) { profile.systemPrompt += "\n\n" + own }
        // What changes from turn to turn goes in the message, not the instructions: those stay the same bytes for the
        // whole conversation, so the provider's prompt cache keeps serving them and the history after them. The task's
        // briefing opens the first message and so stays in the history the model sees on every later turn.
        var lead: [String] = []
        if messages.isEmpty, let briefing = briefing() { lead.append(briefing) }
        if !messages.isEmpty, let lastAnswering, lastAnswering != agent.id {
            lead.append("You are @\(agent.id). The earlier answers in this conversation came from @\(lastAnswering); you take it over from here.")
        }
        let plans = mode == .plan && !rules.allowed(baseTools()).isEmpty
        if let note = modeNote(presentsPlan: plans) { lead.append(note) }
        let consulting = consultingTools(rules)
        let backend = provider.backend(apiKey: apiKey)
        let memory = memory(for: agent)
        if let notes = memory?.prompt() { profile.systemPrompt += "\n\n" + notes }
        var tools = rules.allowed(baseTools() + extraTools(agent) + (memory?.tools ?? []) + dockerTools)
        if plans {
            // In Plan, the agent shows its plan for approval itself, and carries it out in the same turn once approved.
            let handle = agent.id
            tools.append(PresentPlanTool { [weak self] plan in
                await self?.approveOwnPlan(plan, handle: handle) ?? false
            })
            profile.toolNames?.append(PresentPlanTool.name)
        }
        let gate = RiskPolicy { [weak self] call, spec in
            await self?.decide(call, spec: spec) ?? .deny
        }
        let asked = lead.isEmpty ? question : (lead + ["The user's message:\n" + question]).joined(separator: "\n\n")
        let conversation = messages + [MessageAttachments.message(asked, files: files, sees: provider.seesImages, imageText: TaskAttachments.imageText)]
        var started = turn
        started.engine = ([provider.title, model.isEmpty ? nil : model, rules.effort] as [String?]).compactMap { $0 }.joined(separator: " · ")
        turns.append(started)
        let index = turns.count - 1
        isRunning = true
        let generation = conversationGeneration
        task = Task {
            var answered = ""
            var finished = false
            await checkpoint()
            if loadedInstructions == nil {
                let read = await instructions()
                if generation == conversationGeneration { loadedInstructions = .some(read) }
            }
            if case let text?? = loadedInstructions { profile.systemPrompt += "\n\n" + text }
            // An agent kept from tools gets no skills either: they would have it act.
            let book = tools.isEmpty ? nil : await skillBook()
            if let list = book?.prompt() { profile.systemPrompt += "\n\n" + list }
            let tools = tools + (book?.tools ?? [])
            profile.window = await ProviderSettings.window(for: provider, model: model)
            await ProviderSettings.summarizing(&profile, provider: provider)
            // Subagents for any model that calls tools: fresh copies of this agent, their steps in this turn's
            // transcript in the order they happen.
            let (subagentEvents, subagentSink) = AsyncStream.makeStream(of: AgentEvent.self)
            let (subagentSpend, spendSink) = AsyncStream.makeStream(of: (TokenUsage, String).self)
            let (subagentProgress, progressSink) = AsyncStream.makeStream(of: SubagentTool.Progress.self)
            var subagents: [any Tool] = []
            if Self.offersSubagents(provider: provider, tools: tools) {
                // Reading jobs on the provider's cheaper model, as Claude Code's Explore on Haiku.
                var fast = ProviderSettings.subagentProfile(profile, provider: provider)
                if let model = fast?.model { fast?.window = await ProviderSettings.window(for: provider, model: model) }
                subagents.append(SubagentTool(
                    SubagentTool.Setup(backend: backend, profile: profile, tools: tools, gate: gate, fast: fast),
                    report: { subagentSink.yield($0) },
                    onUsage: { usage, model in spendSink.yield((usage, model)) },
                    progress: { progressSink.yield($0) }
                ))
            }
            let profileID = profile.id
            Task {
                for await event in subagentEvents { turns[index].transcript.apply(event) }
            }
            Task {
                for await progress in subagentProgress { helpers.apply(progress) }
            }
            // Each subagent's tokens at the price of the model that spent them.
            Task {
                for await (usage, spentBy) in subagentSpend {
                    onUsage(profileID, provider, spentBy, usage)
                    turns[index].usage = turns[index].usage + usage
                }
            }
            defer { subagentSink.finish(); spendSink.finish(); progressSink.finish() }
            let runtime = AgentRuntime(backend: backend, tools: tools + subagents + consulting, gate: gate, hooks: hooks())
            do {
                // The text of the model turn under way: a restart takes it back from what was answered.
                var turnText = ""
                for try await event in runtime.run(profile, messages: conversation) {
                    turns[index].transcript.apply(event)
                    switch event {
                    case .text(let fragment):
                        answered += fragment
                        turnText += fragment
                    case .toolStarted:
                        turnText = ""
                    case .restarted:
                        answered.removeLast(min(turnText.count, answered.count))
                        turnText = ""
                    case .usage(let usage):
                        onUsage(profile.id, provider, model, usage)
                        turns[index].usage = turns[index].usage + usage
                    case .usageOf(let spentBy, let usage):
                        onUsage(profile.id, provider, spentBy, usage)
                        turns[index].usage = turns[index].usage + usage
                    case .finished(let all): messages = all; finished = true
                    default: break
                    }
                }
            } catch is CancellationError {
            } catch {
                turns[index].errorMessage = error.localizedDescription
            }
            if generation == conversationGeneration { lastAnswering = self.agent.id }
            if !finished, generation == conversationGeneration {
                // The question stays in the conversation, with what came of it, so a follow-up has its context;
                // the steps' tool calls are left out, since some have no results.
                let note = turns[index].errorMessage.map { "[The answer stopped: \($0)]" } ?? "[The user stopped the answer.]"
                let text = answered.isEmpty ? note : answered + "\n\n" + note
                messages = conversation + [ModelMessage(role: .assistant, parts: [.text(text)])]
            }
            isRunning = false
            onTurnFinished(turns[index])
            passOn(finished: finished)
        }
    }

    /// `hand_off` and `ask_agent` for whichever engine answers — AI Studio's own runtime or an agent's program over the
    /// tool bridge. `@lead` runs goals with task tools, so it isn't one to ask; nor are ACP agents, which keep to their
    /// own sessions. Command-line agents answer a question too, reading the project.
    private func consultingTools(_ rules: AgentPolicy) -> [any AgentKit.Tool] {
        let others = consultants().filter { $0.id != agent.id && $0.id != "lead" && !$0.model.hasPrefix("acp:") }
        guard !others.isEmpty, rules.canConsult else { return [] }
        var tools: [any AgentKit.Tool] = []
        if handOffsInARow < Self.handOffLimit {
            tools.append(HandOffTool(agents: others.map(\.id)) { [weak self] handle, note in
                await MainActor.run { self?.pendingHandOff = (handle, note) }
            })
        }
        tools.append(AskAgentTool(agents: others.map { ($0.id, policy($0).summary) }) { [weak self] handle, question in
            guard let self else { throw CancellationError() }
            return try await self.askColleague(handle, question)
        })
        return tools
    }

    #if DEBUG
    /// Made-up helpers for a screenshot of the agent map (`-StudioAgentMap YES`).
    func showDemoHelpers() {
        let now = Date.now
        helpers = [
            AgentHelper(id: UUID(), kind: .subagent, title: "Find where rules reach the prompt", prompt: "Find every place the agent's system prompt is built and list them with paths and lines.",
                        model: "deepseek-chat", startedAt: now.addingTimeInterval(-41), endedAt: now.addingTimeInterval(-19),
                        usage: TokenUsage(input: 27_400, output: 2_100), steps: ["grep systemPrompt", "read_file Studio/AgentSession.swift", "read_file Studio/TaskWorkspaceTasks.swift"],
                        report: "Four places: the turn (AgentSession.swift:279), a colleague's answer (:439), Claude Code's role (:796) and a reading colleague (:499)."),
            AgentHelper(id: UUID(), kind: .subagent, title: "Check the ADR folder", prompt: "List the ADRs in docs/adr and say which one covers agent rules.",
                        model: "deepseek-chat", startedAt: now.addingTimeInterval(-12), usage: TokenUsage(input: 8_900, output: 300),
                        steps: ["list_files docs/adr", "read_file docs/adr/0007-agent-rules.md"]),
            AgentHelper(id: UUID(), kind: .colleague, title: "architect", prompt: "Is it right to keep a role's rules in the project rather than in the repository?",
                        model: "Claude Pro/Max · Claude Code · opus", startedAt: now.addingTimeInterval(-90), endedAt: now.addingTimeInterval(-52),
                        usage: TokenUsage(input: 61_000, output: 1_400), steps: ["read_file PLAN.md"],
                        report: "Yes, for now: templates carry them, and SSH projects need no file written."),
        ]
    }
    #endif

    /// `ask_agent`, kept on the agent map: who was asked what, its steps and tokens as it answers, the answer.
    private func askColleague(_ handle: String, _ question: String) async throws -> String {
        let id = UUID()
        let engine = consultants().first { $0.id == handle }.map { policy($0).summary } ?? ""
        helpers.append(AgentHelper(id: id, kind: .colleague, title: handle, prompt: question, model: engine, startedAt: .now))
        do {
            let answer = try await consult(handle, question)
            helpers.change(id) { $0.endedAt = .now; $0.report = answer }
            return answer
        } catch {
            helpers.change(id) { $0.endedAt = .now; $0.failed = true; $0.report = error.localizedDescription }
            throw error
        }
    }

    /// Once a turn has ended, passes the conversation to the agent it was handed to — if it ended well.
    private func passOn(finished: Bool) {
        defer { pendingHandOff = nil }
        guard let handOff = pendingHandOff, finished, let next = consultants().first(where: { $0.id == handOff.agent }) else { return }
        pendingHandOff = nil
        handOffsInARow += 1
        let note = handOff.note.isEmpty ? String(localized: "Take over from here.") : handOff.note
        if let onHandOff { onHandOff(next, note) } else { agent = next; ask(note, byAgent: true) }
    }

    /// Forgets the conversation as the model sees it, so the next question starts over from the briefing —
    /// as when the task passes to another agent. What was shown stays.
    /// Runs another built-in agent on a question to the end, for `ask_agent`: its own model, the same tools
    /// and the same permission gate, without this conversation. Its answer is all that comes back.
    private func consult(_ handle: String, _ question: String) async throws -> String {
        guard let other = consultants().first(where: { $0.id == handle }) else { throw HostFailure("No agent @\(handle).") }
        let rules = policy(other)
        let (provider, model) = (rules.provider, rules.model)
        if rules.isPaid { try await approvePaidCall(to: other, rules: rules, question: question) }
        if let program = Self.reader(for: other, rules: rules) {
            return try await consultReading(program, other: other, question: question)
        }
        let apiKey = try? provider.keychain.read()
        if provider.needsKey, (apiKey ?? "").isEmpty {
            throw HostFailure(String(localized: "Add an API key for \(provider.title) in Settings → Providers, or pick another provider there."))
        }
        var profile = other
        ProviderSettings.configure(&profile, provider: provider, model: model, effort: rules.effort)
        profile.window = await ProviderSettings.window(for: provider, model: model)
        if let workplace = workplace() { profile.systemPrompt += "\n\n" + workplace }
        if case let text?? = loadedInstructions { profile.systemPrompt += "\n\n" + text }
        if let own = roleRules(other.id) { profile.systemPrompt += "\n\n" + own }
        // A condensed context: what the task is and what happened on it, not the whole conversation.
        if let briefing = briefing() { profile.systemPrompt += "\n\nThe task, in short:\n" + String(briefing.prefix(4_000)) }
        profile.systemPrompt += "\n\n@\(agent.id) asks you this as a colleague; answer it fully, since your answer is all it gets."
        let memory = memory(for: other)
        if let notes = memory?.prompt() { profile.systemPrompt += "\n\n" + notes }
        let runtime = AgentRuntime(
            backend: provider.backend(apiKey: apiKey),
            tools: rules.allowed(baseTools() + extraTools(other) + (memory?.tools ?? []) + dockerTools),
            gate: RiskPolicy { [weak self] call, spec in
                await self?.decide(call, spec: spec) ?? .deny
            },
            hooks: hooks()
        )
        var answer = ""
        for try await event in runtime.run(profile, messages: [.user(question)]) {
            if case .finished(let all) = event, let last = all.last(where: { $0.role == .assistant }) { answer = last.text }
            if case .usage(let usage) = event {
                onUsage(other.id, provider, model, usage)
                runningTurn { $0.usage = $0.usage + usage }
            }
            showTeammate(other.id, event)
        }
        return answer
    }

    /// Subagents go to an agent with tools on a model that calls them; text-only ones (on this Mac, subscriptions)
    /// would never use them.
    static func offersSubagents(provider: ProviderKind, tools: [any AgentKit.Tool]) -> Bool {
        !tools.isEmpty && provider != .onDevice && provider.subscription == nil
    }

    /// The command line that answers for `other` by reading the project itself: a command-line agent, or a teammate
    /// on a subscription that may use tools — Claude Code for Claude's, Codex for ChatGPT's.
    static func reader(for other: AgentProfile, rules: AgentPolicy) -> CLIAgent? {
        // Those over ACP aren't started for a one-off look.
        if let agent = ExternalAgents.shared.cliAgent(for: other) { return agent.acpCommand(freely: false) == nil ? agent : nil }
        guard rules.tools != .none else { return nil }
        switch rules.provider.subscription {
        case .claude?: return .claude
        case .codex?: return .codex
        case nil: return nil
        }
    }

    /// `ask_agent` answered by Claude Code or Codex in a session of its own on the project's host: it looks at the
    /// code itself, and only reads — in a sandbox project too, so a colleague's look changes nothing.
    private func consultReading(_ program: CLIAgent, other: AgentProfile, question: String) async throws -> String {
        let place = try await cliPlace(program) { _ in }
        let found = try await place.host.run(Self.presence(of: program), in: place.folder, timeout: .seconds(60))
        guard found.output.contains("yes") else {
            throw HostFailure("\(program.name) isn’t on the project’s host, so @\(other.id) can’t answer; go on without it.")
        }
        var token: String?
        if program == .claude, place.host is SandboxHost, await DockerSandboxes.hasClaudeToken() {
            token = DockerSandboxes.claudeTokenPlaceholder
        }
        let session = try program.session(on: place.host, in: place.folder, freely: false, claudeToken: token)
        var prompt = "You are @\(other.id)"
        if !other.systemPrompt.isEmpty { prompt += ". " + other.systemPrompt }
        if let own = roleRules(other.id) { prompt += "\n\n" + own }
        prompt += "\n\nThe project is in \(place.folder). Read what you need there; don’t change anything."
        if let briefing = briefing() { prompt += "\n\nThe task, in short:\n" + String(briefing.prefix(4_000)) }
        prompt += "\n\n@\(agent.id) asks you this as a colleague; answer it fully, since your answer is all it gets:\n\n" + question
        var said: [String] = []
        var calls: [String: ToolCall] = [:]
        do {
            for await update in try await session.prompt(prompt) {
                switch update {
                case .message(let text):
                    said.append(text)
                case .tool(let id, let title, let kind, let status):
                    if calls[id] == nil {
                        let call = ToolCall(id: id, name: kind ?? "tool", arguments: .object(["name": .string(title ?? "")]))
                        calls[id] = call
                        showTeammate(other.id, .toolStarted(call))
                    } else if let title, !title.isEmpty, !Self.genericTitles.contains(title) {
                        runningTranscript { $0.describe("@\(other.id)·" + id, as: title) }
                    }
                    if let call = calls[id], status == "completed" || status == "failed" {
                        showTeammate(other.id, .toolFinished(call, ToolResult("", isError: status == "failed")))
                    }
                case .toolDetail(let id, let input, let output, let changes):
                    runningTranscript { $0.detail("@\(other.id)·" + id, input: input, output: output, changes: changes) }
                case .usage(let usage):
                    runningTurn { $0.usage = $0.usage + usage }
                default:
                    break
                }
            }
        } catch {
            await session.close()
            throw error
        }
        await session.close()
        let answer = said.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return answer.isEmpty ? "@\(other.id) gave no answer." : answer
    }

    /// A teammate's steps, as it works on what it was asked, in the turn that asked it: under its name, so the
    /// user sees what it does rather than one long `ask_agent`.
    private func showTeammate(_ handle: String, _ event: AgentEvent) {
        func marked(_ call: ToolCall) -> ToolCall {
            ToolCall(id: "@\(handle)·" + call.id, name: "@\(handle) ↳ \(call.name)", arguments: call.arguments)
        }
        if case .toolStarted(let call) = event, let id = helpers.asking(handle) {
            helpers.change(id) { $0.steps.append(SubagentTool.step(call)) }
        }
        if case .usage(let usage) = event, let id = helpers.asking(handle) {
            helpers.change(id) { $0.usage = $0.usage + usage }
        }
        switch event {
        case .toolStarted(let call): runningTranscript { $0.apply(.toolStarted(marked(call))) }
        case .toolFinished(let call, let result): runningTranscript { $0.apply(.toolFinished(marked(call), result)) }
        case .toolDenied(let call): runningTranscript { $0.apply(.toolDenied(marked(call))) }
        case .toolOutput(let id, let text): runningTranscript { $0.apply(.toolOutput(id: "@\(handle)·" + id, text: text)) }
        default: break
        }
    }

    /// Changes the transcript of the turn under way, if one is.
    private func runningTranscript(_ change: (inout RunTranscript) -> Void) {
        runningTurn { change(&$0.transcript) }
    }

    private func runningTurn(_ change: (inout Turn) -> Void) {
        guard isRunning, !turns.isEmpty else { return }
        change(&turns[turns.count - 1])
    }

    /// An external agent's engine as the turn shows it: the program, and its model as it says.
    private var externalEngine: String {
        let program = ExternalAgents.shared.cliAgent(for: agent)?.name ?? ExternalAgents.shared.agent(for: agent)?.name ?? engineProgram?.name
        let option = agentOptions.first { $0.category == "model" }
        let model = option.flatMap { option in option.choices.first { $0.value == option.currentValue }?.name ?? option.currentValue }
            ?? (engineProgram != nil ? policy(agent).model : nil)
        return [program, model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// A paid teammate is called only with the user's yes, and not past its daily limit.
    private func approvePaidCall(to other: AgentProfile, rules: AgentPolicy, question: String) async throws {
        let key = "PaidCalls.\(other.id).\(Date.now.formatted(.iso8601.year().month().day()))"
        let made = UserDefaults.standard.integer(forKey: key)
        guard rules.dailyLimit <= 0 || made < rules.dailyLimit else {
            throw HostFailure("@\(other.id) was called \(made) times today, its limit; go on without it or ask the user.")
        }
        let spec = ToolSpec(
            name: "ask_agent.@\(other.id)",
            description: String(localized: "A paid call to @\(other.id) on \(rules.provider.title) · \(rules.model) (\(made + 1) of \(rules.dailyLimit) today)."),
            risk: .external, alwaysAsks: true
        )
        let call = ToolCall(id: UUID().uuidString, name: spec.name, arguments: .object(["question": .string(String(question.prefix(500)))]))
        guard await decide(call, spec: spec, evenIfAllowed: true) == .allow else {
            throw HostFailure("The user declined the paid call to @\(other.id).")
        }
        UserDefaults.standard.set(made + 1, forKey: key)
    }

    /// Takes up a kept conversation, as a chat's after a relaunch; nothing happens once this one has begun.
    func resume(from kept: [ModelMessage]) {
        guard messages.isEmpty, turns.isEmpty else { return }
        messages = kept
    }

    #if DEBUG
    func showDemoRun() {
        turns.append(Turn(agentID: agent.id, question: "Why does the build fail?", transcript: .preview,
                          engine: "Anthropic · claude-opus-5-5 · high", usage: TokenUsage(input: 182_400, output: 9_300)))
    }
    #endif

    /// Whether Compact has something to sum up: AI Studio's own conversation past its first turn, or a Claude Code
    /// session that has been asked something.
    var canCompact: Bool {
        guard !isRunning else { return false }
        if external != nil { return compactsExternally }
        return messages.filter { $0.role == .user }.count > 1
    }

    /// Claude Code takes `/compact` as a message, by `claude -p` and through its ACP adapter alike.
    private var compactsExternally: Bool {
        external is ClaudeCodeSession || externalEngine.localizedCaseInsensitiveContains("claude")
    }

    /// Sums the conversation up so the next turns read less: the agent's program compacts its own session; AI
    /// Studio's own conversation becomes a summary and its latest turn. Shown as a turn of its own.
    func compact() {
        guard canCompact else { return }
        if external != nil {
            ask("/compact")
            return
        }
        let rules = policy(agent)
        let (provider, model) = (rules.provider, rules.model)
        let apiKey = provider.isOnThisMac ? nil : try? provider.keychain.read()
        var profile = agent
        ProviderSettings.configure(&profile, provider: provider, model: model, effort: rules.effort)
        var turn = Turn(agentID: agent.id, question: String(localized: "Compact the conversation"), files: [])
        turn.engine = [provider.title, model].filter { !$0.isEmpty }.joined(separator: " · ")
        turns.append(turn)
        let index = turns.count - 1
        isRunning = true
        let generation = conversationGeneration
        let earlier = messages
        task = Task {
            profile.window = await ProviderSettings.window(for: provider, model: model)
            await ProviderSettings.summarizing(&profile, provider: provider)
            let runtime = AgentRuntime(backend: provider.backend(apiKey: apiKey), tools: [])
            do {
                let (compacted, events) = try await runtime.compact(earlier, profile: profile)
                for event in events {
                    turns[index].transcript.apply(event)
                    // The summary the conversation goes on from, to read.
                    if case .compacted(let summary) = event { turns[index].transcript.apply(.text(summary)) }
                    if case .usage(let usage) = event {
                        onUsage(profile.id, provider, model, usage)
                        turns[index].usage = turns[index].usage + usage
                    }
                    if case .usageOf(let spentBy, let usage) = event {
                        onUsage(profile.id, provider, spentBy, usage)
                        turns[index].usage = turns[index].usage + usage
                    }
                }
                if generation == conversationGeneration { messages = compacted }
            } catch is CancellationError {
            } catch {
                turns[index].errorMessage = error.localizedDescription
            }
            isRunning = false
        }
    }

    func startFresh() {
        stop()
        messages = []
        lastAnswering = nil
        conversationGeneration += 1
        loadedInstructions = nil
        loadedSkills = nil
        closeExternal()
    }

    private func closeExternal() {
        if let external { Task { await external.close() } }
        toolsRelay?.stop()
        toolsRelay = nil
        external = nil
        externalAgentID = nil
        // A `claude -p` session started again with another model goes on with the conversation it resumes.
        externalAsked = claudeResume != nil || acpResume != nil
        agentOptions = []
    }

    /// Where the user's choice of an agent's option is kept, so its next session starts with it.
    static func optionKey(agent: String, option: String) -> String { "AgentOption.\(agent).\(option)" }

    /// Takes a new ACP session's options: the user's earlier choices set again, then followed as they change.
    private func adopt(_ session: ExternalAgentSession) async {
        let agentID = agent.id
        if engineProgram != nil {
            // A role's engine names its model and effort: the agent's nearest choices are set.
            let rules = policy(agent)
            let effort = rules.effort ?? ProviderSettings.effort(for: rules.provider)
            for option in await session.configOptions {
                let wanted: String? = switch option.category {
                case "model": rules.model == SubscriptionBackend.defaultModel ? nil : Self.closest(rules.model, in: option.choices)
                case "thought_level": effort.flatMap { level in option.choices.first { $0.value == level }?.value }
                default: nil
                }
                if let wanted, wanted != option.currentValue { try? await session.setOption(option.id, to: wanted) }
            }
            await session.onConfigOptions { [weak self] options in
                Task { @MainActor [weak self] in self?.agentOptions = options }
            }
            agentOptions = await session.configOptions
            await applyMode(to: session)
            return
        }
        for option in await session.configOptions {
            guard let wanted = UserDefaults.standard.string(forKey: Self.optionKey(agent: agentID, option: option.id)),
                  wanted != option.currentValue, option.choices.contains(where: { $0.value == wanted }) else { continue }
            try? await session.setOption(option.id, to: wanted)
        }
        await session.onConfigOptions { [weak self] options in
            Task { @MainActor [weak self] in self?.agentOptions = options }
        }
        agentOptions = await session.configOptions
        await applyMode(to: session)
    }

    /// The agent's choice for a model id: the same value, else the one whose value or name has its family and
    /// version ("claude-opus-5-5" → "opus" or "Opus 5.5").
    static func closest(_ model: String, in choices: [AgentConfigOption.Choice]) -> String? {
        if let same = choices.first(where: { $0.value == model }) { return same.value }
        let words = model.lowercased().split(separator: "-").map(String.init)
        guard let family = ["fable", "opus", "sonnet", "haiku"].first(where: words.contains) else { return nil }
        let version = words.drop { $0 != family }.dropFirst().joined(separator: ".")
        let named = choices.filter { ($0.value + " " + $0.name).lowercased().contains(family) }
        return (named.first { !version.isEmpty && ($0.value + " " + $0.name).lowercased().contains(version) } ?? named.first)?.value
    }

    /// Sets one of the external agent's options for this session and the next ones.
    func setAgentOption(_ id: String, to value: String) {
        UserDefaults.standard.set(value, forKey: Self.optionKey(agent: agent.id, option: id))
        if let claude = external as? ClaudeCodeSession {
            // `claude -p` takes its model and effort when it starts: the next turn starts it again, resuming this one.
            if let index = agentOptions.firstIndex(where: { $0.id == id }) { agentOptions[index].currentValue = value }
            let options = agentOptions
            Task {
                let id = await claude.sessionID
                guard !self.isRunning, self.external === claude else { return }
                // Before closing: the resumed conversation has the role and the briefing already.
                self.claudeResume = id
                self.closeExternal()
                self.agentOptions = options
            }
            return
        }
        guard let session = external as? ExternalAgentSession else { return }
        Task {
            do {
                try await session.setOption(id, to: value)
            } catch {
                self.optionError = error.localizedDescription
            }
        }
    }

    /// Why the agent didn't take an option, shown once under the field.
    var optionError: String?

    // MARK: External agents

    /// What starts the external agent this session's agent stands for; nil for AI Studio's own agents. `index` is
    /// the turn whose transcript shows how starting goes.
    private func externalStart(turn index: Int) -> (@MainActor () async throws -> any CodingAgentSession)? {
        if let agent = ExternalAgents.shared.agent(for: self.agent) {
            return { try await self.externalSession(agent) }
        }
        guard let agent = ExternalAgents.shared.cliAgent(for: self.agent) ?? engineProgram else { return nil }
        // In a Docker Sandbox project it works in a sandbox of its own; on this Mac, an SSH host or an Apple
        // container through its ACP adapter, which asks before it changes anything.
        if agent == .codex, let place = place(), !(place.host is SandboxHost) {
            return { try await self.codexSession(place, turn: index) }
        } else if let place = place(), !(place.host is SandboxHost), let adapter = ExternalAgents.shared.adapter(for: agent) {
            return { try await self.externalSession(adapter) }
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
        guard rules.tools != .none, let program = rules.provider.subscription else { return nil }
        return program == .claude ? .claude : .codex
    }

    /// The role's instructions, for the program that acts for it.
    private var engineRole: String? {
        guard engineProgram != nil else { return nil }
        let instructions = agent.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = "You work as @\(agent.id) in AI Studio."
        if !instructions.isEmpty { text += " Your instructions:\n" + instructions }
        if let own = roleRules(agent.id) { text += "\n\n" + own }
        if policy(agent).tools == .readOnly { text += "\nYou may only read: don't change files or run commands that change anything." }
        return text
    }

    /// Whether an external agent is being started without a question, for its options.
    private(set) var isPreparing = false
    private var preparing: Task<Void, Never>?

    /// Starts the external agent without a question, so its model, mode and effort can be chosen before the first one.
    func prepareExternal() {
        guard !isRunning, !isPreparing, externalAgentID != agent.id || external == nil,
              let start = externalStart(turn: -1) else { return }
        closeExternal()
        isPreparing = true
        optionError = nil
        let handle = agent.id
        preparing = Task {
            do {
                // The bridged tools are listed as the program starts: the role's skills found first.
                if setsSkills(handle) { _ = await skillBook() }
                let session = try await start()
                if agent.id == handle {
                    external = session
                    externalAgentID = handle
                } else {
                    await session.close()
                }
            } catch {
                optionError = error.localizedDescription
            }
            isPreparing = false
            preparing = nil
        }
    }

    /// A turn of an external agent over ACP: started on the project's host the first time, it keeps its
    /// session; its messages and tool calls fill the transcript, its requests to act come to the approval bar.
    private func askExternal(_ question: String, files: [URL] = [], start: @escaping @MainActor () async throws -> any CodingAgentSession) {
        let turn = Turn(agentID: self.agent.id, question: question, files: files)
        let question = MessageAttachments.prompt(question, files: files.map(TaskAttachments.forAgent))
        turns.append(turn)
        let index = turns.count - 1
        isRunning = true
        let started = preparing
        if started == nil, externalAgentID != self.agent.id { closeExternal() }
        task = Task {
            do {
                // An agent being started for its options is waited for, then used.
                await started?.value
                if externalAgentID != self.agent.id { closeExternal() }
                await checkpoint()
                // Before the program starts: it lists the bridged tools, `use_skill` among them, as it does.
                let skillsNote = externalAsked ? nil : await engineSkills()
                let session = try await start()
                if let problem = toolsProblem {
                    toolsProblem = nil
                    turns[index].transcript.apply(.text(String(localized: "Without AI Studio’s tools here: \(problem)") + "\n\n"))
                }
                external = session
                externalAgentID = self.agent.id
                // Its first question carries the briefing, a session started for its options included.
                let opening = (externalAsked ? [] : [engineRole, skillsNote, briefing()].compactMap { $0 }) + [modeNote(presentsPlan: bridgeToken != nil)].compactMap { $0 }
                externalAsked = true
                turns[index].engine = externalEngine
                let prompt = opening.isEmpty ? question : (opening + [question]).joined(separator: "\n\n")
                var calls: [String: ToolCall] = [:]
                externalTurnOpen = true
                defer { externalTurnOpen = false }
                pendingHandOff = nil
                for await update in try await session.prompt(prompt) {
                    switch update {
                    case .message(let text):
                        turns[index].transcript.apply(.text(text))
                    case .thought(let text):
                        turns[index].transcript.think(text)
                    case .toolDetail(let id, let input, let output, let changes):
                        turns[index].transcript.detail(id, input: input, output: output, changes: changes)
                    case .tool(let id, let title, let kind, let status):
                        if calls[id] == nil {
                            let call = ToolCall(id: id, name: kind ?? "tool", arguments: .object(["name": .string(title ?? "")]))
                            calls[id] = call
                            turns[index].transcript.apply(.toolStarted(call))
                        } else if let title, !title.isEmpty, !Self.genericTitles.contains(title) {
                            // The first word is often only "Terminal" or "Read": the command or file comes after.
                            turns[index].transcript.describe(id, as: title)
                        }
                        if let call = calls[id], status == "completed" || status == "failed" {
                            turns[index].transcript.apply(.toolFinished(call, ToolResult("", isError: status == "failed")))
                        }
                    case .plan:
                        break
                    case .usage(let usage):
                        turns[index].usage = turns[index].usage + usage
                        // A role on a subscription counts toward the project's spend as its API turns do.
                        if engineProgram != nil {
                            let rules = policy(agent)
                            onUsage(agent.id, rules.provider, rules.model, usage)
                        }
                    case .finished(let reason):
                        turns[index].engine = externalEngine
                        if reason == "refusal" { turns[index].transcript.apply(.refused) }
                        turns[index].transcript.apply(.finished([]))
                    }
                }
            } catch is CancellationError {
                pendingHandOff = nil
            } catch {
                turns[index].errorMessage = error.localizedDescription
                pendingHandOff = nil
                closeExternal()
            }
            isRunning = false
            onTurnFinished(turns[index])
            // A program handed the task on through the bridge: the next agent takes it, as after AI Studio's own turn.
            passOn(finished: !Task.isCancelled)
        }
    }

    /// A shell line printing `yes` where the program is, looked for as it is started: on the PATH, where its
    /// installer puts it, in an editor's extension.
    static func presence(of agent: CLIAgent) -> String {
        agent.presence
    }

    /// A command-line agent where the project runs: started once, kept between turns.
    private func cliSession(_ agent: CLIAgent, turn index: Int) async throws -> any CodingAgentSession {
        if let external { return external }
        let place = try await cliPlace(agent) { [weak self] note in
            guard let self, self.turns.indices.contains(index) else { return }
            self.turns[index].transcript.apply(.text(note + "\n"))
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
            effort = rules.effort ?? ProviderSettings.effort(for: rules.provider)
        } else if agent == .claude {
            // `claude -p` lists nothing itself: its model and effort are offered as an ACP agent's would be.
            model = UserDefaults.standard.string(forKey: Self.optionKey(agent: self.agent.id, option: ClaudeCodeSession.modelOption))
            effort = UserDefaults.standard.string(forKey: Self.optionKey(agent: self.agent.id, option: ClaudeCodeSession.effortOption))
            agentOptions = Self.claudeOptions(model: model, effort: effort)
        }
        let resume = claudeResume
        claudeResume = nil
        return try agent.session(on: place.host, in: place.folder, freely: place.freely, claudeToken: token,
                                 model: model, effort: effort, resume: resume, tools: await studioTools(on: place.host))
    }

    /// The `claude -p` session to continue: one closed to start again with another model or effort.
    private var claudeResume: String?
    /// An ACP agent's session closed by Stop, continued by the next one started (`ExternalAgentSession.continueSession`).
    private var acpResume: String?

    /// A new ACP session, or the one Stop closed taken up again; a new one when it can't be.
    private func begin(_ session: ExternalAgentSession, tools: StudioToolsServer?) async throws {
        let mcp = tools?.acp ?? .array([])
        if let id = acpResume {
            acpResume = nil
            if await session.canContinue, (try? await session.continueSession(id, mcpServers: mcp, meta: tools?.acpMeta)) != nil { return }
            // Not taken up: the role and the briefing go again with the next message.
            externalAsked = false
        }
        try await session.startSession(mcpServers: mcp, meta: tools?.acpMeta)
    }

    /// Claude Code's choices, named in the user's language.
    private static func claudeOptions(model: String?, effort: String?) -> [AgentConfigOption] {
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

    /// Copilot, OpenCode, Kiro or Cursor from its sbx kit, over its own ACP mode: in its sandbox it acts freely,
    /// so what it asks is allowed; elsewhere it asks the user as an external agent does.
    private func acpSession(_ agent: CLIAgent, command: String, place: (host: any ProjectHost, folder: String, freely: Bool)) async throws -> any CodingAgentSession {
        let handle = self.agent.id
        let freely = place.freely
        let session = try ExternalAgentSession(name: agent.name, launch: place.host.launch(agent.found(running: command), in: place.folder), host: place.host, folder: place.folder) { [weak self] request in
            if freely { return (request.options.first { $0.kind == "allow_once" } ?? request.options.first { $0.kind.hasPrefix("allow") })?.id }
            return await self?.decideExternal(request, handle: handle)
        }
        try await session.connect()
        do {
            let tools = await studioTools(on: place.host)
            try await begin(session, tools: tools)
        } catch let error as ACPConnection.RemoteError where error.needsAuthentication {
            await session.close()
            throw HostFailure(agent.service == nil
                ? String(localized: "\(agent.name) needs you to log in: open a terminal in its sandbox (Sandboxes) and run \(agent.program) login.")
                : String(localized: "\(agent.name) needs you to log in: open Agents and log it in for sandboxes."))
        }
        await adopt(session)
        external = session
        externalAgentID = handle
        return session
    }

    private func externalSession(_ agent: ExternalAgent) async throws -> any CodingAgentSession {
        if let external { return external }
        guard let place = place() else { throw HostFailure(String(localized: "External agents work in a project.")) }
        let handle = self.agent.id
        let session = try await ExternalAgents.shared.start(agent, on: place.host, in: place.folder) { [weak self] request in
            await self?.decideExternal(request, handle: handle)
        }
        do {
            let tools = await studioTools(on: place.host)
            try await begin(session, tools: tools)
        } catch let error as ACPConnection.RemoteError where error.needsAuthentication {
            await session.close()
            throw HostFailure(String(localized: "\(agent.name) needs you to log in: open Agents, choose Check on its card and log in, or give it an API key."))
        }
        await adopt(session)
        external = session
        externalAgentID = handle
        return session
    }

    /// Codex through its own app-server where the project runs: it asks before it runs or changes anything, as the
    /// ACP agents do. Logged in on its host already, or here with the OpenAI key given for it.
    private func codexSession(_ place: (host: any ProjectHost, folder: String), turn index: Int) async throws -> any CodingAgentSession {
        if let external { return external }
        let handle = self.agent.id
        let session = try await ExternalAgents.shared.startCodex(on: place.host, in: place.folder, tools: await studioTools(on: place.host), progress: { [weak self] note in
            guard let self, self.turns.indices.contains(index) else { return }
            self.turns[index].transcript.apply(.text(note + "\n"))
        }) { [weak self] request in
            await self?.decideExternal(request, handle: handle)
        }
        do {
            if try await !session.isLoggedIn() {
                guard place.host is LocalHost, let key = ExternalAgents.shared.codexKey else {
                    throw HostFailure(String(localized: "Codex needs you to log in: run codex login where the project is, or on this Mac give it an OpenAI key in Agents."))
                }
                try await session.logIn(apiKey: key)
            }
            try await session.startSession()
        } catch {
            await session.close()
            throw error
        }
        if turns.indices.contains(index) { turns[index].transcript = RunTranscript() }
        external = session
        externalAgentID = handle
        return session
    }

    /// The approval bar for an external agent's request; "for this agent" picks its always-allow option.
    private func decideExternal(_ request: AgentPermissionRequest, handle: String) async -> String? {
        let name = "\(handle).\(request.kind ?? "act")"
        let spec = ToolSpec(name: name, description: request.title, risk: Self.risk(ofACPKind: request.kind))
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
        switch mode.verdict(for: judged, spec: request.kind == "execute" ? ToolSpec(name: "shell", description: request.title, risk: .external, alwaysAsks: true) : spec) {
        case .allow: return allowOnce?.id
        case .refuse: return nil
        case .ask: break
        }
        if AgentGrants.tools(for: handle).contains(name) { return (allowAlways ?? allowOnce)?.id }
        let decision = await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation))
        }
        guard decision == .allow else { return nil }
        return (AgentGrants.tools(for: handle).contains(name) ? (allowAlways ?? allowOnce) : allowOnce)?.id
    }

    /// Titles an agent gives a tool call before it says what the call does.
    static let genericTitles: Set<String> = ["Terminal", "Read", "Write", "Edit", "Preparing file…", "Search", "Fetch"]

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
                guard self.external === claude, !self.isRunning else { return }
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
                guard self.external === acp, !self.isRunning else { return }
                if await acp.canContinue, let id = await acp.sessionID {
                    let options = self.agentOptions
                    self.acpResume = id
                    self.closeExternal()
                    self.agentOptions = options
                } else {
                    try? await Task.sleep(for: .milliseconds(4_500))
                    if self.external === acp, self.externalTurnOpen, !self.isRunning { self.closeExternal() }
                }
            }
        } else if let external {
            let stopping = external
            Task {
                try? await stopping.cancel()
                try? await Task.sleep(for: .seconds(5))
                if self.external === stopping, self.externalTurnOpen, !self.isRunning { self.closeExternal() }
            }
        }
        task?.cancel()
        task = nil
        // The turn ends here, not when the agent says so: its running steps show as stopped, not spinning on.
        if let index = turns.indices.last, !turns[index].transcript.isFinished {
            turns[index].transcript.apply(.finished([]))
        }
        // Not running first, so the denied request doesn't read as the agent going on.
        isRunning = false
        while approval != nil { resolve(.deny) }
    }

    /// Requests that come while one is shown — subagents working side by side — wait their turn.
    private var waitingApprovals: [Approval] = []

    private func queue(_ request: Approval) {
        if approval == nil { approval = request } else { waitingApprovals.append(request) }
    }

    func resolve(_ choice: Choice) {
        guard let approval else { return }
        self.approval = waitingApprovals.isEmpty ? nil : waitingApprovals.removeFirst()
        switch choice {
        case .once:
            approval.reply.resume(returning: .allow)
        case .forAgent:
            AgentGrants.allow(approval.spec.name, for: agent.id)
            approval.reply.resume(returning: .allow)
        case .everything:
            approval.reply.resume(returning: .allow)
            // Not for a paid call: switching to Auto doesn't spend money unasked.
            if !approval.spec.name.hasPrefix("ask_agent.@") { mode = .auto }
            return
        case .deny:
            approval.reply.resume(returning: .deny)
        }
        // What waits and is now allowed — the same tool for this agent, or everything — goes on without asking.
        guard choice != .deny, let next = self.approval, !next.spec.alwaysAsks, !next.spec.name.hasPrefix("ask_agent.@") else { return }
        if mode.verdict(for: next.call, spec: next.spec) == .allow || AgentGrants.tools(for: agent.id).contains(next.spec.name) { resolve(.once) }
    }

    /// Stops the run and forgets the conversation.
    func reset() {
        stop()
        messages = []
        turns = []
        closeExternal()
    }

    /// `evenIfAllowed` asks whatever the mode: a paid call costs money.
    private func decide(_ call: ToolCall, spec: ToolSpec, evenIfAllowed: Bool = false) async -> PermissionDecision {
        if !evenIfAllowed {
            switch mode.verdict(for: call, spec: spec) {
            case .allow: return .allow
            case .refuse(let reason): return .refuse(reason)
            case .ask: break
            }
        }
        if !spec.alwaysAsks, AgentGrants.tools(for: agent.id).contains(spec.name) { return .allow }
        return await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation))
        }
    }

    /// The agent asks to leave its plan mode with a plan: always the user's to approve, whatever the mode. Approved,
    /// the conversation goes on in Accept edits — or Auto, if chosen — and the agent leaves its plan mode for the
    /// matching one; refused, it keeps planning.
    private func approvePlan(_ request: AgentPermissionRequest, handle: String) async -> String? {
        let detail = try? JSONValue(json: Data(request.detail.utf8))
        let plan = detail?["plan"]?.stringValue ?? request.detail
        let name = "\(handle).switch_mode"
        let call = ToolCall(id: UUID().uuidString, name: name, arguments: .object(["plan": .string(plan)]))
        let spec = ToolSpec(name: name, description: request.title, risk: .write, alwaysAsks: true)
        let decision = await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation))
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

    // MARK: AI Studio's tools for agents' own programs

    /// This conversation's place on the tool bridge, once an agent's program was given AI Studio's tools.
    private var bridgeToken: String?

    /// The relay carrying AI Studio's tools to a project's host elsewhere, kept while the agent's program runs there.
    private var toolsRelay: HostSocketRelay?
    /// Why the program on the project's host was started without AI Studio's tools, to say in its turn.
    private var toolsProblem: String?

    /// AI Studio's tools as an MCP server for the agent's program — Claude Code, Codex, any ACP agent — so each works by
    /// the same scenario: the project's tasks and MCP servers, `present_plan` in Plan, every call through this
    /// conversation's mode and permission gate. On this Mac the program starts `AIStudio mcp tools` itself; on an SSH
    /// host, in a Docker Sandbox or an Apple container it reaches one here through `HostSocketRelay`.
    func studioTools(on host: any ProjectHost) async -> StudioToolsServer? {
        guard let executable = Bundle.main.executablePath else { return nil }
        if bridgeToken == nil {
            bridgeToken = try? ToolBridge.shared.register(.init(
                tools: { [weak self] in await self?.bridgedTools().map(\.spec) ?? [] },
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

    /// What the program gets: the agent's extra tools its rules allow — @lead's tasks, the task's diff, the project's MCP
    /// servers — passing the task on and asking another agent, and in Plan the way to present its plan.
    private func bridgedTools() -> [any AgentKit.Tool] {
        let rules = policy(agent)
        var tools = rules.allowed(extraTools(agent)) + consultingTools(rules)
        if rules.tools != .none, setsSkills(agent.id), let loadedSkills, loadedSkills.agent == agent.id {
            tools += loadedSkills.book.tools
        }
        if mode == .plan {
            let handle = agent.id
            tools.append(PresentPlanTool { [weak self] plan in await self?.approveOwnPlan(plan, handle: handle) ?? false })
        }
        return tools
    }

    private func bridgedCall(_ name: String, _ arguments: JSONValue) async -> ToolResult {
        guard let tool = bridgedTools().first(where: { $0.spec.name == name }) else {
            return ToolResult("There is no tool named \(name) here.", isError: true)
        }
        let call = ToolCall(id: UUID().uuidString, name: name, arguments: arguments)
        switch await decide(call, spec: tool.spec(for: arguments)) {
        case .allow: break
        case .deny: return ToolResult("The user declined this action.", isError: true)
        case .refuse(let reason): return ToolResult(reason, isError: true)
        }
        do {
            return try await tool.call(arguments)
        } catch {
            return ToolResult("The tool failed: \(error.localizedDescription)", isError: true)
        }
    }

    /// The plan of one of AI Studio's own agents, shown as an ACP agent's is; approved, the conversation goes on in
    /// Accept edits — or Auto, if chosen — so what the plan does next runs.
    private func approveOwnPlan(_ plan: String, handle: String) async -> Bool {
        let name = "\(handle).present_plan"
        let call = ToolCall(id: UUID().uuidString, name: name, arguments: .object(["plan": .string(plan)]))
        let spec = ToolSpec(name: name, description: "Approve the plan", risk: .write, alwaysAsks: true)
        let decision = await withCheckedContinuation { continuation in
            queue(Approval(call: call, spec: spec, reply: continuation))
        }
        guard decision == .allow else { return false }
        if mode == .plan { chosenMode = .acceptEdits }
        lastMode = mode
        return true
    }

    /// What the agent is told of its mode with the question: Plan's rules — with `present_plan` when it has it — or
    /// that the plan is approved once it's left.
    private func modeNote(presentsPlan: Bool = false) -> String? {
        defer { lastMode = mode }
        if mode == .plan { return presentsPlan ? AgentMode.planToolInstructions : AgentMode.planInstructions }
        if lastMode == .plan { return "Plan mode is over: the user approved going ahead. Carry out the plan." }
        return nil
    }

    /// How much harm an ACP agent's kind of request can do: looking reads, editing writes, the rest reaches out.
    static func risk(ofACPKind kind: String?) -> ToolRisk {
        switch kind {
        case "read", "search", "think": .read
        case "edit", "move", "delete": .write
        default: .external
        }
    }

    /// A new session's mode, set before its first question: Claude Code's adapter starts in its own Auto, where it
    /// decides itself what to run.
    private func applyMode(to session: ExternalAgentSession) async {
        guard let index = agentOptions.firstIndex(where: { $0.category == "mode" || $0.id == AgentConfigOption.modesID }),
              let wanted = mode.agentNames.first(where: { name in agentOptions[index].choices.contains { $0.value == name } }),
              wanted != agentOptions[index].currentValue else { return }
        agentOptions[index].currentValue = wanted
        try? await session.setOption(agentOptions[index].id, to: wanted)
    }

    /// Sets the external agent's own mode to the nearest of this one's, where it offers modes.
    /// Not remembered as the agent's option: the mode is the conversation's.
    private func applyModeToExternal() {
        guard let session = external as? ExternalAgentSession,
              let index = agentOptions.firstIndex(where: { $0.category == "mode" || $0.id == AgentConfigOption.modesID }),
              let wanted = mode.agentNames.first(where: { name in agentOptions[index].choices.contains { $0.value == name } }),
              wanted != agentOptions[index].currentValue else { return }
        let id = agentOptions[index].id
        agentOptions[index].currentValue = wanted
        Task { try? await session.setOption(id, to: wanted) }
    }
}
