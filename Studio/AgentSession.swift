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
        let reply: CheckedContinuation<PermissionDecision, Never>
        let requester: String
        var requiresExplicitChoice = false
    }

    typealias Choice = AgentPermissionPolicy.Choice

    /// One question and how the agent answered it.
    struct Turn: Identifiable {
        let id = UUID()
        /// When it was asked: what came meanwhile — a comment from the tracker — goes after it in the conversation.
        let asked = Date.now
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
        var inputEstimate = RequestEstimate()
        /// `usage` is guessed (an ACP agent that tells its tokens only at the end, or never), shown with ≈.
        var estimated = false
        /// The agent went on by itself, with no question: its background work came back.
        var unprompted = false
        /// What the user wrote while it worked: in the conversation from the moment it was sent, pending until the
        /// agent takes it into the turn.
        var added: [AddedMessage] = []
    }

    /// Where the project is and how to work there, for the agent's instructions; nil outside projects.
    var workplace: () -> String? = { nil }
    /// Whether the task is to get its own working copy before its next turn, and making it: nil when made, else
    /// why not (see TaskOwnCopies).
    var needsOwnCopy: () -> Bool = { false }
    var makeOwnCopy: () async -> String? = { nil }
    /// Making the task's own working copy before a turn.
    private(set) var isMakingOwnCopy = false
    var runState: AgentRunState {
        AgentRunState(running: isRunning, preparingCopy: isMakingOwnCopy, starting: isPreparing,
                      approval: approval != nil, pauseRequested: pauseRequested, waitingAtStep: waitingAtStep,
                      background: worksInBackground, pausedMessages: queuePaused && queueCount > 0)
    }
    var canStop: Bool { runState.canStop }
    var onStartBlocked: () -> Void = {}
    var onUserStop: () -> Void = {}
    var willSendQueued: Bool { !queuePaused && !queued.isEmpty }
    /// The project's instructions for agents (its repositories' `AGENTS.md`), read once per conversation.
    var instructions: () async -> String? = { nil }
    /// The project's rules for one agent, by its handle (Edit Project → Rules); nil when it has none.
    var roleRules: (String) -> String? = { _ in nil }
    /// The agents this one may ask with `ask_agent`, besides itself; the built-in ones only.
    var consultants: () -> [AgentProfile] = { [] }
    /// Each model turn's tokens, for spend: who, on which provider and model.
    /// `provider`: a provider's raw value, or for an agent's own program the program (`cli:claude`, `acp:<id>`).
    /// `estimated`: guessed, as the agent told no count of its own (see `UsageRecord.estimated`).
    var onUsage: (_ agentID: String, _ provider: String, _ model: String, _ usage: TokenUsage, _ estimated: Bool) -> Void = { _, _, _, _, _ in }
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
    func policy(_ agent: AgentProfile) -> AgentPolicy {
        // Read, so a view showing the policy draws again when an engine is saved where it can't watch: a project's
        // settings or UserDefaults. The no-key warning under the field kept the old provider until then.
        _ = engineChanges
        return basePolicy(agent).applying(chatEngines[agent.id])
    }
    /// Counts engines saved, for views that show the policy.
    private(set) var engineChanges = 0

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
        defer { engineChanges += 1 }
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
        let before = agentID == agent.id ? engineProgram : nil
        chatEngines[agentID] = engine.flatMap { $0.isEmpty ? nil : $0 }
        guard agentID == agent.id else { return }
        if isRunning {
            // The running turn stays with its program and keeps its session under it; the switch lands after the turn.
            if before != engineProgram, sessionProgramPin == nil { sessionProgramPin = .some(before) }
            return
        }
        if before != engineProgram {
            switchedProgram()
        } else if engineProgram != nil, external != nil {
            // A running command-line agent took its model when it started: the next turn starts it with the new one.
            closeExternal()
        }
    }
    /// The program the running turn started on, when the user switched to another one during it.
    var sessionProgramPin: CLIAgent??

    /// Another program can't go on with the old one's session: it starts afresh, with the briefing. Its own session
    /// from before is dropped too, since it missed what the other program did meanwhile.
    func switchedProgram() {
        sessionProgramPin = nil
        claudeResume = nil
        acpResume = nil
        externalAsked = false
        if external != nil { closeExternal() }
        keptSession = nil
    }
    /// A project team's member by handle, and saving one changed in the chat's menu; nil outside a project's team.
    var teamMember: ((String) -> ProjectAgent?)?
    var setTeamMember: ((ProjectAgent) -> Void)?
    /// Passes the conversation to another agent with a note, after an agent's `hand_off`; by default the next
    /// agent just takes the next turn here. A task records it in its history instead.
    var onHandOff: ((AgentProfile, String) -> Void)?
    /// A hand-off asked for during the running turn.
    var pendingHandOff: (agent: String, note: String)?
    var delegationRefusal: () -> String? = { nil }
    var taskInstructions: () -> String? = { nil }
    var workAlone: (() -> Void)?
    var transfers = TaskRepetition()
    var reportHistory = TaskRepetition()
    /// The agent's tools before any of its own: the built-in ones, or those of the project's host.
    var baseTools: () -> [any Tool] = { BuiltinTools.all() + MacAppTools.all }
    /// Chat overrides follow the role. Explicit task choices survive a hand-off.
    var agent: AgentProfile {
        didSet {
            if oldValue.id != agent.id, scope == .chats { chosenMode = nil }
        }
    }
    /// The mode picked for this conversation; nil while it is the agent's own.
    var chosenMode: AgentMode?
    /// Only the question submitted by the scheduler. A later user message keeps the conversation's normal mode.
    private(set) var isAutomationTurn = false
    var automationReport: URL?
    var taskModeChanged: (() -> Void)?
    private(set) var inheritedAuto = false

    func inheritAuto(_ enabled: Bool) {
        guard inheritedAuto != enabled else { return }
        inheritedAuto = enabled
        guard chosenMode == nil else { return }
        applyModeToExternal()
        if enabled { updateWaitingRequests(for: .auto) }
    }

    func resumeInheritedAuto() {
        guard inheritedAuto else { return }
        chosenMode = nil
        applyModeToExternal()
        updateWaitingRequests(for: .auto)
        taskModeChanged?()
    }

    /// How freely the agent acts here: Manual, Accept edits, Plan or Auto. Switched with ⇧Tab under the message field.
    var mode: AgentMode {
        get { chosenMode ?? (isAutomationTurn ? AutomationTurn.mode : (inheritedAuto ? .auto : defaultMode)) }
        set {
            chosenMode = newValue
            applyModeToExternal()
            updateWaitingRequests(for: newValue)
            taskModeChanged?()
        }
    }

    private func updateWaitingRequests(for newValue: AgentMode) {
        while let waiting = approval {
            switch newValue.verdict(for: waiting.call, spec: waiting.spec) {
            case .allow where !waiting.requiresExplicitChoice && (newValue == .auto || !waiting.spec.name.hasPrefix("ask_agent.@")): resolve(.once)
            case .refuse: resolve(.deny)
            default: return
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
    var lastMode: AgentMode?
    /// What the agent should know before its first question in this conversation, such as a task's history;
    /// added to its instructions.
    var briefing: () -> String? = { nil }
    var taskTitle: () -> String = { "" }
    /// Tools an agent gets besides the built-in ones, such as `@lead`'s task tools.
    var extraTools: (AgentProfile) -> [any Tool] = { _ in [] }
    /// Waits for what `extraTools` gives to be there — the project's MCP servers connected — before an agent's own
    /// program starts and reads its tools.
    var prepareTools: () async -> Void = {}
    var projectToolRevision: () -> UUID? = { nil }
    var serverToolNames: () -> [String] = { [] }
    @ObservationIgnored var bridgedServers: [String] = []
    @ObservationIgnored var listedServers: [String] = []
    @ObservationIgnored var bridgedRevision: UUID?
    /// The project's host and main folder, where an external agent runs; nil outside projects.
    var place: () -> (host: any ProjectHost, folder: String)? = { nil }
    /// Where a command-line agent runs: its own sandbox in a sandbox project (made if missing), or the
    /// project's host; and whether it may act freely there.
    var cliPlace: (CLIAgent, @escaping @MainActor (String) -> Void) async throws -> (host: any ProjectHost, folder: String, freely: Bool) = { _, _ in
        throw HostFailure(String(localized: "External agents work in a project."))
    }
    /// Called when a turn ends — answered, failed or stopped — so it can be kept.
    var onTurnFinished: (Turn) -> Void = { _ in }
    var turns: [Turn] = [] {
        didSet {
            // Batches contain only text, thoughts and tool output. Only SessionTurns needs them.
            if !flushingFragments { updateTurnInfo() }
        }
    }

    @ObservationIgnored private var flushingFragments = false
    private(set) var firstQuestionAt: Date?
    private(set) var turnCount = 0
    private(set) var lastTurnFailed = false
    private(set) var firstActiveTurn: Int?
    private(set) var addedCount = 0
    private(set) var lastUsage: TokenUsage?
    private(set) var dockActivity: String?
    private(set) var completedKeys: Set<ChatList.KeptKey> = []
    private struct SavedTurn: Equatable {
        let id: Turn.ID
        let files: [URL]
        let answer: String

        init(_ turn: Turn) {
            id = turn.id
            files = turn.files
            answer = turn.transcript.text
        }
    }
    @ObservationIgnored private var savedTurns: [SavedTurn] = []

    private func updateTurnInfo() {
        let last = turns.last
        if firstQuestionAt != turns.first?.asked { firstQuestionAt = turns.first?.asked }
        if turnCount != turns.count { turnCount = turns.count }
        let failed = last?.errorMessage != nil
        if lastTurnFailed != failed { lastTurnFailed = failed }
        if !updatingLiveStep {
            let first = turns.firstIndex { !$0.transcript.isFinished && $0.errorMessage == nil }
            if firstActiveTurn != first { firstActiveTurn = first }
        }
        let added = last?.added.count ?? 0
        if addedCount != added { addedCount = added }
        if lastUsage != last?.usage { lastUsage = last?.usage }
        let steps = last?.transcript.steps
        let step = steps?.last(where: { $0.state == .running }) ?? steps?.last
        let activity = step.map { $0.subject.isEmpty ? $0.tool : "\($0.tool) \($0.subject)" }
        if dockActivity != activity { dockActivity = activity }

        if !updatingLiveStep { updateCompletedKeys() }
    }

    @ObservationIgnored private var updatingLiveStep = false

    private func updateCompletedKeys() {
        // A provider can fail with its final fragment still buffered. The same turn ID
        // then has different text after flushStream, so compare the saved content too.
        let completed = turns.lazy.filter { $0.transcript.isFinished || $0.errorMessage != nil }
        let current = completed.map(SavedTurn.init)
        guard !savedTurns.elementsEqual(current) else { return }
        savedTurns = Array(current)
        completedKeys = Set(completed.map { turn in
            let prompt = self.scope == .chats ? ChatList.prompt(turn) : turn.question
            return ChatList.KeptKey(prompt: prompt, answer: turn.transcript.text)
        })
    }
    /// The subagents the agent started and the colleagues it asked in this conversation, for the agent map.
    var helpers: [AgentHelper] = [] {
        didSet {
            let working = helpers.contains(where: \.keepsTaskAtWork)
            if working != worksInBackground {
                worksInBackground = working
                onBackgroundChanged(working)
            }
            var prior: [UUID: Bool] = [:]
            for helper in oldValue where helper.kind == .command { prior[helper.id] = helper.isRunning }
            for helper in helpers where helper.kind == .command && prior[helper.id] != helper.isRunning {
                onCommandChanged(helper)
            }
        }
    }
    /// Subagents, workflows and commands left running in the background, after the turn that started them too: the
    /// task stays at work while they are (the user, 2026-12-24: a release building in the background showed the task
    /// as waiting for them). A command meant to run until stopped, such as a dev server, doesn't: it has its subtask,
    /// and the task is the user's again.
    private(set) var worksInBackground = false
    /// A command left running in the background started or ended: its task shows it as a subtask.
    var onCommandChanged: (AgentHelper) -> Void = { _ in }
    /// Those commands' subtasks, by helper.
    @ObservationIgnored var commandTasks: [UUID: ProjectTask.ID] = [:]
    /// Called when the first helper starts or the last one ends: a task stays at work while its helpers are.
    var onBackgroundChanged: (Bool) -> Void = { _ in }
    var releaseCompletedTask: () -> Void = {}
    /// The agent's program's background work by its id, to its helper on the map.
    @ObservationIgnored var workHelpers: [String: UUID] = [:]
    /// What the user wrote while AI Studio's own agent worked, not yet taken by it between its steps.
    @ObservationIgnored var pendingInterjections: [Queued] = []
    /// What AI Studio's own agent took of them in the turn under way, for the conversation kept if the turn stops.
    @ObservationIgnored var takenInterjections: [String] = []
    /// Whether AI Studio's own runtime is running the turn: only then do interjections wait for its next step —
    /// an external agent kept from earlier in the conversation doesn't take them meanwhile.
    var runtimeTurnOpen = false
    private var pauseSignal: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
    var pauseRequested: Bool { pauseSignal != nil }
    private(set) var waitingAtStep = false

    func toggleStepPause() {
        guard runtimeTurnOpen else { return }
        if pauseRequested { resumeSteps() }
        else { pauseSignal = AsyncStream.makeStream(of: Void.self) }
    }

    private func resumeSteps() {
        pauseSignal?.continuation.finish()
        pauseSignal = nil
    }

    private func waitForStep() async throws {
        defer { waitingAtStep = false }
        while let signal = pauseSignal {
            waitingAtStep = true
            for await _ in signal.stream {}
            try Task.checkCancellation()
        }
    }
    /// How many times the agent was stopped: work deferred past a stop — a message the program wouldn't take —
    /// doesn't start the agent again after it.
    @ObservationIgnored var stops = 0
    @ObservationIgnored var suppressUnprompted = false
    /// Ends the listening to the last program's background work and its turns of its own.
    @ObservationIgnored var stopListening: () -> Void = {}
    /// The message being written and its files, not sent yet: kept while another task or chat is looked at.
    var draft = ""
    var draftFiles: [URL] = []
    /// Whether the agents' panel over the message field is open.
    var showsAgents = false
    @ObservationIgnored var lastActivity = Date.now
    var quietInterval: TimeInterval { max(0, Date.now.timeIntervalSince(lastActivity)) }
    var awaitingProgress: Bool { runState == .running && quietInterval >= 120 }
    var isRunning = false {
        didSet {
            if !isRunning { flushStream() }
            if oldValue, !isRunning, let pin = sessionProgramPin {
                // Switched away and back during the turn: the same program goes on with its session.
                if pin == engineProgram { sessionProgramPin = nil } else { switchedProgram() }
            }
            if oldValue, !isRunning, isAutomationTurn {
                if let report = automationReport, let index = turns.indices.last,
                   turns[index].errorMessage == nil, turns[index].transcript.isFinished {
                    do {
                        let answer = try AutomationTurn.completedAnswer(turns[index].transcript.text, report: report, since: turns[index].asked)
                        turns[index].transcript.setFinalAnswer(answer)
                    } catch {
                        turns[index].errorMessage = error.localizedDescription
                    }
                }
                automationReport = nil
                isAutomationTurn = false
                applyModeToExternal()
            }
            // What AI Studio's own agent didn't take before its run ended waits for the next turn, first.
            if oldValue, !isRunning, !pendingInterjections.isEmpty {
                // Not shown twice: they leave "Added while it worked" and wait, queued, to go as the next question.
                if let last = turns.indices.last {
                    for left in pendingInterjections { turns[last].added.discard(left.id) }
                }
                let start = queued.firstIndex { !$0.isPriority } ?? queued.endIndex
                queued.insert(contentsOf: pendingInterjections, at: start)
                pendingInterjections = []
            }
            if oldValue, !isRunning { deliverQueued() }
            if oldValue, !isRunning { releaseCompletedTask() }
            if !oldValue, isRunning {
                inspection = TaskInspection()
                prolongedInspection = false
                recentTools = TaskRepetition()
                repetitiveTools = false
                lastActivity = .now
                onTurnStarted()
            }
        }
    }
    /// Called as each turn starts, however it was asked for — by the user, a queued message or another agent.
    var onTurnStarted: () -> Void = {}
    /// What the user wrote while the agent was at work (the user, 2026-12-14: nothing could be added then): each
    /// goes to the agent as the next turn once this one is over, in order, unless taken back.
    var queued: [Queued] = [] {
        didSet { saveQueue() }
    }
    @ObservationIgnored var addedFiles: [UUID: [URL]] = [:]
    var saveInterruptedDraft: () -> Void = {}
    var saveQueue: () -> Void = {}
    var reports: [TaskReport] = [] { didSet { saveQueue() } }
    var resumeReports: () -> Void = {}
    var queueCount: Int { queued.count + reports.count }

    func toggleQueuePause() {
        if queuePaused { reportHistory = TaskRepetition() }
        queuePaused.toggle()
        // Only an explicit resume may start a report ahead of the next user turn.
        if !queuePaused && queued.isEmpty { resumeReports() }
    }

    var queuePaused = false {
        didSet {
            guard oldValue != queuePaused else { return }
            saveQueue()
            if !queuePaused { deliverQueued() }
        }
    }

    @ObservationIgnored private var streamed: [Turn.ID: RunTranscript.StreamBatch] = [:]
    @ObservationIgnored var readingOffset: CGFloat?
    @ObservationIgnored var historyLimit = 0
    @ObservationIgnored var earlierTaskEntries = 0
    @ObservationIgnored private var visibleChats: Set<UUID> = []
    @ObservationIgnored private var readingChats: Set<UUID> = []
    @ObservationIgnored private var movingChats: Set<UUID> = []

    // Keep ordered stream batches off the layout path during a gesture. A structural
    // event or another visible window can still force an immediate update.
    func setScrolling(_ moving: Bool, in id: UUID) {
        if moving {
            movingChats.insert(id)
        } else if movingChats.remove(id) != nil, !streamed.isEmpty {
            scheduleFlush()
        }
    }

    func setReading(_ reading: Bool, in id: UUID) {
        if reading {
            readingChats.insert(id)
        } else if readingChats.remove(id) != nil, !streamed.isEmpty {
            scheduleFlush()
        }
    }

    func showChat(_ id: UUID) {
        if visibleChats.insert(id).inserted, visibleChats.count == 1 { flushStream() }
    }

    func hideChat(_ id: UUID) {
        visibleChats.remove(id)
        readingChats.remove(id)
        movingChats.remove(id)
        if !streamed.isEmpty { scheduleFlush() }
    }

    @ObservationIgnored private var streamFlush: Task<Void, Never>?

    /// Adds an event to a turn: text waits a moment with what follows it; anything else writes out what waits first,
    /// so the order stays as it came.
    func record(_ event: AgentEvent, in index: Int) {
        guard turns.indices.contains(index) else { return }
        lastActivity = .now
        let id = turns[index].id
        if streamed[id, default: .init()].enqueue(event, for: turns[index].transcript) {
            scheduleFlush()
            return
        }
        flushStream()
        // A step inside an unfinished turn cannot change the completed history.
        if case .finished = event {
            turns[index].transcript.apply(event)
            return
        }
        updatingLiveStep = !turns[index].transcript.isFinished && turns[index].errorMessage == nil
        defer { updatingLiveStep = false }
        turns[index].transcript.apply(event)
        switch event {
        case .toolFinished(let call, _), .toolDenied(let call):
            if let step = turns[index].transcript.steps.last(where: { $0.id == call.id }) { recordStep(step, in: index) }
        default: break
        }
    }

    private func scheduleFlush() {
        guard streamFlush == nil else { return }
        // A reader above the live tail needs fewer layout passes. Another window
        // following this session still gets the normal stream cadence.
        let delay: Duration = visibleChats.isEmpty ? .milliseconds(350)
            : visibleChats.isSubset(of: readingChats) ? .milliseconds(160) : .milliseconds(80)
        streamFlush = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            if !visibleChats.isEmpty, visibleChats.isSubset(of: movingChats) {
                streamFlush = nil
                return
            }
            flushStream()
        }
    }

    /// Writes what streamed into its turns now.
    func flushStream() {
        streamFlush?.cancel()
        streamFlush = nil
        guard !streamed.isEmpty else { return }
        let waiting = streamed
        streamed = [:]
        flushingFragments = true
        var changedCompletedAnswer = false
        defer {
            flushingFragments = false
            if changedCompletedAnswer { updateCompletedKeys() }
        }
        for (id, parts) in waiting {
            guard !parts.isEmpty, let index = turns.lastIndex(where: { $0.id == id }) else { continue }
            if parts.hasText && (turns[index].errorMessage != nil || turns[index].transcript.isFinished) {
                changedCompletedAnswer = true
            }
            parts.apply(to: &turns[index].transcript)
        }
    }
    /// How a queued message is sent — through the task, for a task's conversation; a plain `ask` otherwise.
    var sendQueued: ((Queued) -> Void)?

    typealias Queued = TaskQueue.Message

    func queue(_ text: String, files: [URL]) {
        queued.append(Queued(text: text, files: retainedAttachments(files)))
        // The turn ended while it was being given to it: nothing else would send it.
        if !isRunning { deliverQueued() }
    }

    /// The next message waiting, after the turn's own follow-ups (a hand-off) have had their moment.
    func deliverQueued() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.willSendQueued, !self.isRunning, !self.isMakingOwnCopy else { return }
            let next = self.queued.removeFirst()
            if next.automation {
                self.ask(next.text, files: next.files, automation: true)
                return
            }
            if let send = self.sendQueued { send(next) } else { self.ask(next.text, files: next.files) }
        }
    }
    var approval: Approval? {
        didSet { if (oldValue == nil) != (approval == nil) { onApprovalChanged(approval != nil) } }
    }
    /// Where this conversation's permissions are set: its project, or the chats.
    var scope = AgentModes.Scope.chats
    var permissionEnvironment: () -> String? = { nil }
    /// Called when the agent starts or stops waiting for the user's answer, whether or not anyone looks.
    var onApprovalChanged: (Bool) -> Void = { _ in }
    /// The conversation so far as the model sees it, so a follow-up continues it.
    var messages: [ModelMessage] = []
    /// Bumped when the conversation starts over, so a stopped turn finishing late leaves the new one alone.
    var conversationGeneration = 0
    /// Who answered last in this conversation, so the next agent learns the earlier answers weren't its own.
    var lastAnswering: String?
    /// The instructions as read for this conversation; nil until its first question.
    var loadedInstructions: String??
    @ObservationIgnored private var mainInstructions = InstructionCache()
    @ObservationIgnored private var helperInstructions = InstructionCache()
    /// Keep notes stable for the conversation so the prompt cache can reuse them.
    var loadedMemory: (agent: String, notes: String?)?
    /// The skills found for this conversation's agent, once for each agent that answers.
    var loadedSkills: (agent: String, book: SkillBook)?
    /// The skills a role has: this Mac's and a project's in its repositories, as the project's settings for that
    /// role give them — all, the picked ones, none, and its own.
    var skills: (_ agent: String) async -> [Skill] = { _ in await Skills.onMac() }
    /// Whether the project sets a role's skills; then an agent's own program — Claude Code, Codex — is given them too,
    /// over the tool bridge, in place of only its own.
    var setsSkills: (_ agent: String) -> Bool = { _ in false }

    /// The answering agent's skills, found the first time it answers in this conversation.
    func skillBook() async -> SkillBook {
        let handle = agent.id
        if let loadedSkills, loadedSkills.agent == handle { return loadedSkills.book }
        let generation = conversationGeneration
        let book = SkillBook(await skills(handle))
        if generation == conversationGeneration, agent.id == handle { loadedSkills = (handle, book) }
        return book
    }

    /// What an agent's own program is told of its role's skills, when the project sets them.
    func engineSkills() async -> String? {
        guard policy(agent).tools != .none, setsSkills(agent.id) else { return nil }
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
    @ObservationIgnored private var inspection = TaskInspection()
    private(set) var prolongedInspection = false
    @ObservationIgnored private var recentTools = TaskRepetition()
    private(set) var repetitiveTools = false
    var journal: TaskJournal?
    var saveJournal: (TaskJournal) -> Void = { _ in }
    var captureResult: (UUID) async -> Void = { _ in }

    func recordStep(_ step: RunTranscript.Step, in index: Int) {
        let key = [step.tool, String(step.subject.prefix(500)), String(step.output.suffix(300)), String(describing: step.state)].joined(separator: "\n")
        prolongedInspection = inspection.record(tool: step.tool, observation: key, at: step.startedAt)
        repetitiveTools = recentTools.repeats(key)
        recentTools.record(key)
        guard journal?.id == turns[index].id else { return }
        let paths = step.changes.map(\.path)
        journal?.steps.append(.init(tool: step.tool, succeeded: step.state == .done, files: paths, subject: step.subject))
        if let journal { saveJournal(journal) }
    }
    var task: Task<Void, Never>?
    /// The external agent's ACP session, kept between turns so it remembers them.
    var external: (any CodingAgentSession)? {
        didSet {
            guard (external as AnyObject?) !== (oldValue as AnyObject?) else { return }
            sentServiceScope = false
            sentMCPPreference = nil
            stopListening()
            stopListening = {}
            if let external { listen(to: external) }
        }
    }
    @ObservationIgnored var deliveredSkills = SkillDelivery()
    var externalAgentID: String?
    var externalRoute: ExternalRoute?
    /// Whether the external session has had a question yet.
    var externalAsked = false
    var sentServiceScope = false
    var sentMCPPreference: Bool?
    /// How the external agent's last turn ended (`end_turn`, `cancelled`…): only one that finished starts
    /// the next in a new session when its conversation grew large.
    var lastExternalFinish: String?
    /// Whether the external agent's turn is still going: the stream of its updates hasn't ended.
    var externalTurnOpen = false
    /// What the external agent lets the user choose for its session — model, mode, thinking — once it has started.
    var agentOptions: [AgentConfigOption] = [] {
        didSet {
            guard modeAfterPlan, let current = agentOptions.first(where: { $0.category == "mode" || $0.id == AgentConfigOption.modesID })?.currentValue,
                  !AgentMode.plan.agentNames.contains(current) else { return }
            modeAfterPlan = false
            applyModeToExternal()
        }
    }
    /// An approved plan's mode waits for the agent to leave its own plan mode.
    var modeAfterPlan = false

    /// Keep tool discovery independent of startup. A program may read its MCP catalogue only once.
    var dockerTools: [any Tool] {
        let selected = UserDefaults.standard.string(forKey: "ContainersEngine")
        let intel = selected == ContainerService.intel.engine.socket.path(percentEncoded: false)
        let service = intel ? ContainerService.intel : ContainerService.shared
        let socket = service.engine.socket
        if let selected, !selected.isEmpty, selected != socket.path(percentEncoded: false) {
            return [ExternalEngineNotice()]
        }
        let docker = DockerTools(api: DockerAPI(socket: socket))
        var result = docker.managedTools(engineName: intel ? "Intel x86_64" : "main", allowsStart: true) {
            try await service.startForAgent()
        }
        if let location = place(), location.host is LocalHost, location.folder.hasPrefix("/") {
            result += docker.projectTools(directory: URL(filePath: location.folder), socket: socket,
                                          compose: ToolUpdates.compose.installed?.executable,
                                          buildx: ToolUpdates.buildx.installed?.executable)
        }
        return result.map { BoundEngineTool(base: $0, selection: selected ?? "") }
    }

    /// The agent's memory here: the notes for everywhere and, in a project, the project's.
    func memory(for agent: AgentProfile) -> AgentMemory? {
        guard let store = MemoryBook.store else { return nil }
        let project: UUID? = if case .project(let id) = scope { id } else { nil }
        return AgentMemory(store: store, projectID: project, agentID: agent.id)
    }

    init(agent: AgentProfile = .general) {
        self.agent = agent
    }

    /// `byAgent` when another agent's `hand_off` asks, so hand-offs in a row are counted until the user writes.
    /// `files` are copied into AI Studio's attachments first, so the turn keeps them as they were.
    func ask(_ question: String, files: [URL] = [], byAgent: Bool = false, automation: Bool = false) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning, !question.isEmpty || !files.isEmpty else { return }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo"), UserDefaults.standard.bool(forKey: "StudioTestCascade") {
            turns.append(Turn(agentID: agent.id, question: question, files: files))
            isRunning = true
            Task { @MainActor in
                guard let i = self.turns.indices.last else { return }
                self.turns[i].transcript.apply(.text("Verified\nPASSED"))
                self.turns[i].transcript.apply(.finished([]))
                self.isRunning = false
                self.onTurnFinished(self.turns[i])
            }
            return
        }
        #endif
        // Written while the working copy is being made: queued, in view at once, rather than lost.
        if isMakingOwnCopy {
            if !byAgent { queued.append(Queued(text: question, files: files, automation: automation)) }
            return
        }
        if queuePaused && queueCount == 0 && !byAgent && !automation { queuePaused = false }
        // A task that works in its own worktree gets it first: the tools, the instructions and the agent's program
        // are all made for where it works. The question shows meanwhile, in its turn, which the real one replaces.
        if needsOwnCopy() {
            isMakingOwnCopy = true
            let requestedAt = stops
            let waiting = Turn(agentID: agent.id, question: question, files: files)
            turns.append(waiting)
            Task {
                let failure = await makeOwnCopy()
                isMakingOwnCopy = false
                guard requestedAt == stops else {
                    if let index = turns.firstIndex(where: { $0.id == waiting.id }) {
                        turns[index].errorMessage = String(localized: "Stopped")
                    }
                    if !willSendQueued { onStartBlocked() }
                    deliverQueued()
                    return
                }
                turns.removeAll { $0.id == waiting.id }
                if let failure {
                    var turn = Turn(agentID: agent.id, question: question, files: files)
                    turn.errorMessage = failure
                    turns.append(turn)
                    if !queued.isEmpty { queuePaused = true }
                    onStartBlocked()
                } else {
                    ask(question, files: files, byAgent: byAgent, automation: automation)
                }
                // What was written meanwhile goes after it, if nothing else would send it.
                deliverQueued()
            }
            return
        }
        if !byAgent { transfers = TaskRepetition() }
        var files = files
        if !files.isEmpty {
            let folder = UUID()
            guard TaskAttachments.set(files, of: folder) else {
                var turn = Turn(agentID: agent.id, question: question, files: files)
                turn.errorMessage = String(localized: "Could not save the attachments.")
                turns.append(turn)
                if !queued.isEmpty { queuePaused = true }
                onStartBlocked()
                return
            }
            files = TaskAttachments.files(of: folder)
        }
        isAutomationTurn = automation
        defer { if !isRunning { isAutomationTurn = false } }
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
            turn.errorMessage = String(localized: "Add an API key for \(provider.title) in Agents → Providers, or pick another provider there.")
            turns.append(turn)
            if !queued.isEmpty { queuePaused = true }
            onStartBlocked()
            return
        }
        var profile = agent
        ProviderSettings.configure(&profile, provider: provider, model: model, effort: rules.effort)
        let preferMCP = rules.tools != .none && MCPPreference.enabled
        let sections: [String?] = [profile.systemPrompt, workplace(), roleRules(agent.id),
                                   rules.tools != .none ? ToolLoading.serviceScope : nil,
                                   preferMCP ? ToolLoading.preference(external: false) : nil]
        // Subagents' instructions: the role, the workplace, its rules and the project's AGENTS.md — not the memory
        // notes or the skills list, which a one-job copy doesn't use and pays for on every one of its steps.
        // What changes from turn to turn goes in the message, not the instructions: those stay the same bytes for the
        // whole conversation, so the provider's prompt cache keeps serving them and the history after them. The task's
        // briefing opens the first message and so stays in the history the model sees on every later turn.
        var lead: [String] = []
        if let note = taskInstructions() { lead.append(note) }
        if messages.isEmpty, let briefing = briefing() { lead.append(briefing) }
        if !messages.isEmpty, let lastAnswering, lastAnswering != agent.id {
            lead.append("You are @\(agent.id). The earlier answers in this conversation came from @\(lastAnswering); you take it over from here.")
        }
        let plans = mode == .plan && !rules.allowed(baseTools()).isEmpty
        if let note = modeNote(presentsPlan: plans) { lead.append(note) }
        let consulting = consultingTools(rules)
        let backend = provider.backend(apiKey: apiKey)
        let memory = memory(for: agent)
        // The notes as they were when the conversation began: read anew at each turn, a note any agent wrote anywhere
        // changed the instructions, and the provider's prompt cache then read the whole conversation at full price.
        // What this agent remembers meanwhile is in its own history.
        if loadedMemory?.agent != agent.id { loadedMemory = (agent.id, memory?.prompt()) }
        let notes = loadedMemory?.notes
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
        let history = messages
        var started = turn
        started.engine = ([provider.title, model.isEmpty ? nil : model, rules.effort] as [String?]).compactMap { $0 }.joined(separator: " · ")
        turns.append(started)
        let index = turns.count - 1
        isRunning = true
        let generation = conversationGeneration
        task = Task {
            var answered = ""
            var finished = false
            var pausedForReads = false
            await checkpoint()
            if loadedInstructions == nil {
                let read = await instructions()
                if generation == conversationGeneration { loadedInstructions = .some(read) }
            }
            let projectInstructions = loadedInstructions ?? nil
            // An agent kept from tools gets no skills either: they would have it act.
            if projectToolRevision() != nil, rules.tools != .none {
                await prepareTools()
                tools.removeAll { $0 is MCPTool }
                tools += rules.allowed(extraTools(agent).filter { $0 is MCPTool })
            }
            // Build the first-turn inventory only after MCP discovery and the agent's allowlist.
            if history.isEmpty {
                let visible = tools.filter { profile.toolNames?.contains($0.spec.name) ?? true }
                if !visible.isEmpty {
                    lead.insert(AgentProductNote.note(tools: visible, external: false, preferMCP: preferMCP), at: 0)
                }
            }
            let asked = lead.isEmpty ? question : (lead + ["The user's message:\n" + question]).joined(separator: "\n\n")
            let conversation = history + [MessageAttachments.message(asked, files: files, sees: provider.seesImages, imageText: TaskAttachments.imageText)]
            let book = tools.isEmpty ? nil : await skillBook()
            profile.systemPrompt = mainInstructions.assemble(sections + [notes, projectInstructions, book?.prompt()])
            let tools = tools + (book?.tools ?? [])
            profile.window = await ProviderSettings.window(for: provider, model: model)
            await ProviderSettings.summarizing(&profile, provider: provider)
            // Subagents for any model that calls tools: fresh copies of this agent, their steps in this turn's
            // transcript in the order they happen.
            let (subagentEvents, subagentSink) = AsyncStream.makeStream(of: AgentEvent.self)
            let profileID = profile.id
            let account: @MainActor @Sendable (TokenUsage, String) -> Void = { [self] usage, spentBy in
                onUsage(profileID, provider.rawValue, spentBy, usage, false)
                turns[index].usage = turns[index].usage + usage
            }
            let (subagentProgress, progressSink) = AsyncStream.makeStream(of: SubagentTool.Progress.self)
            let estimate: @MainActor @Sendable (RequestEstimate, Bool) -> Void = { [self] value, delegated in
                turns[index].inputEstimate.add(value, subagent: delegated)
            }
            var subagents: [any Tool] = []
            if delegationRefusal() == nil, Self.offersSubagents(provider: provider, tools: tools) {
                // Reading jobs on the provider's cheaper model, as Claude Code's Explore on Haiku.
                var lean = profile
                lean.systemPrompt = helperInstructions.assemble(sections + [projectInstructions])
                // One job each: a run that needs more than this many steps should have been split.
                lean.maxSteps = min(lean.maxSteps, Self.subagentSteps)
                var fast = ProviderSettings.subagentProfile(lean, provider: provider)
                if let model = fast?.model { fast?.window = await ProviderSettings.window(for: provider, model: model) }
                var helper = SubagentTool(
                    SubagentTool.Setup(backend: backend, profile: lean, tools: tools, gate: gate, fast: fast, hooks: hooks()),
                    report: { subagentSink.yield($0) },
                    progress: { progressSink.yield($0) }
                )
                helper.accountUsage = { usage, model in await account(usage, model) }
                helper.observeRequest = { await estimate($0, true) }
                helper.beforeStep = {
                    if let reason = await MainActor.run(body: { self.delegationRefusal() }) { throw HostFailure(reason) }
                }
                subagents.append(helper)
            }
            Task {
                for await event in subagentEvents { record(event, in: index) }
            }
            Task {
                for await progress in subagentProgress { helpers.apply(progress) }
            }
            defer {
                subagentSink.finish(); progressSink.finish()
                // Stopped: its subagents' ends would come into a stream already finished, and they would show at
                // work for good — and keep the task "running" with them (a review, 2026-12-17).
                if Task.isCancelled, turns.last?.id == started.id {
                    let programs = Set(workHelpers.values)
                    for helper in helpers where helper.isRunning && helper.kind == .subagent && !programs.contains(helper.id) {
                        helpers.change(helper.id) { $0.endedAt = .now; $0.stopped = true }
                    }
                }
            }
            var runtime = AgentRuntime(backend: backend, tools: tools + subagents + consulting, gate: gate, hooks: hooks())
            let projectID: UUID? = if case .project(let id) = self.scope { id } else { nil }
            runtime.fallbackModel = ModelBackup.choice(handle: profile.id, provider: provider, project: projectID)
            runtime.verifyBeforeFinishing = true
            runtime.editReview = "AI Studio: before finishing, compare the diff to the original request. Run relevant builds and tests after the final edit within the allowed scope. Fix failures or report any unverified requirements."
            runtime.beforeStep = { try await self.waitForStep() }
            runtime.accountUsage = { usage, model in await account(usage, model) }
            runtime.observeRequest = { await estimate($0, false) }
            runtime.interjections = { await self.takeInterjections() }
            guard turns.last?.id == started.id else { return }
            runtimeTurnOpen = true
            takenInterjections = []
            defer {
                if turns.last?.id == started.id { runtimeTurnOpen = false; resumeSteps() }
            }
            do {
                // The text of the model turn under way: a restart takes it back from what was answered.
                var turnText = ""
                try Task.checkCancellation()
                for try await event in runtime.run(profile, messages: conversation) {
                    try Task.checkCancellation()
                    record(event, in: index)
                    switch event {
                    case .text(let fragment):
                        answered += fragment
                        turnText += fragment
                    case .toolStarted:
                        turnText = ""
                    case .restarted(let reason):
                        if case .fallback(let backup) = reason {
                            turns[index].engine = provider.title + " · " + profile.model + " → " + backup
                        }
                        answered.removeLast(min(turnText.count, answered.count))
                        turnText = ""
                    case .finished(let all): messages = all; finished = true
                    default: break
                    }
                }
            } catch is CancellationError {
            } catch let pause as RepeatedFileChecks {
                guard turns.last?.id == started.id else { return }
                if generation == conversationGeneration {
                    messages = pause.messages
                    pausedForReads = true
                    queuePaused = true
                }
                turns[index].errorMessage = pause.localizedDescription
            } catch {
                guard turns.last?.id == started.id else { return }
                holdAutomaticTurns()
                turns[index].errorMessage = error.localizedDescription
            }
            guard turns.last?.id == started.id else { return }
            if generation == conversationGeneration { lastAnswering = self.agent.id }
            if !finished, !pausedForReads, generation == conversationGeneration {
                // The question stays in the conversation, with what came of it, so a follow-up has its context;
                // the steps' tool calls are left out, since some have no results.
                let note = turns[index].errorMessage.map { "[The answer stopped: \($0)]" } ?? "[The user stopped the answer.]"
                var text = answered.isEmpty ? note : answered + "\n\n" + note
                // What the user added while it worked, which the model had read, stays in what it reads next.
                if !takenInterjections.isEmpty {
                    text += "\n\n[While I worked, the user also wrote:\n" + takenInterjections.joined(separator: "\n---\n") + "]"
                }
                messages = conversation + [ModelMessage(role: .assistant, parts: [.text(text)])]
            }
            await captureResult(started.id)
            guard turns.last?.id == started.id else { return }
            isRunning = false
            onTurnFinished(turns[index])
            passOn(finished: finished)
        }
    }

    /// `hand_off` and `ask_agent` for whichever engine answers — AI Studio's own runtime or an agent's program over the
    /// tool bridge. `@lead` runs goals with task tools, so it isn't one to ask; nor are ACP agents, which keep to their
    /// own sessions. Command-line agents answer a question too, reading the project.
    func consultingTools(_ rules: AgentPolicy) -> [any AgentKit.Tool] {
        let others = consultants().filter { $0.id != agent.id && $0.id != "lead" && !$0.model.hasPrefix("acp:") }
        guard !others.isEmpty, rules.canConsult else { return [] }
        var tools: [any AgentKit.Tool] = []
        // Always there, refusing past the limit: the tools stay the same from turn to turn.
        tools.append(HandOffTool(agents: others.map(\.id), repeats: { [weak self] handle, note in
            await MainActor.run { self?.transfers.repeats(TaskRepetition.transfer(to: handle, note: note)) ?? true }
        }, refusal: { [weak self] in
            await MainActor.run {
                guard let self else { return "Session closed." }
                return self.delegationRefusal()
            }
        }) { [weak self] handle, note in
            await MainActor.run { self?.pendingHandOff = (handle, note) }
        })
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
            AgentHelper(id: UUID(), kind: .subagent, title: "Review the migration", prompt: "Read the new migration and the code that uses the column; report anything that breaks old rows.",
                        model: "claude-haiku-5-5", startedAt: now.addingTimeInterval(-25), usage: TokenUsage(input: 31_200, output: 0),
                        steps: ["Read Sources/Store/Migrations.swift", "Grep payment_kind"], activity: "Running Read Sources/Store/TaskStore.swift"),
            AgentHelper(id: UUID(), kind: .command, title: "Run the test suite", prompt: "swift test --package-path Packages/StudioKit",
                        model: "", startedAt: now.addingTimeInterval(-70)),
        ]
        // Workflows: one at work in its second phase, one of its agents quiet too long; one killed with the program.
        let working = WorkflowProgress(phases: ["Implement", "Review", "Fix & verify"], agents: [
            .init(index: 1, label: "implement", phase: "Implement", state: .done, model: "claude-sonnet-5-5", lastStep: "Bash swift test --filter Colima",
                  toolCalls: 51, tokens: 1_840_000, startedAt: now.addingTimeInterval(-1260), lastNewsAt: now.addingTimeInterval(-420),
                  endedAt: now.addingTimeInterval(-420), result: "ColimaEngines starts the profile a Run's docker needs; 51 tests pass."),
            .init(index: 2, label: "review:bugs", phase: "Review", state: .working, model: "claude-opus-5-5", lastStep: "Read Sources/Running/ColimaEngines.swift",
                  toolCalls: 14, startedAt: now.addingTimeInterval(-415), lastNewsAt: now.addingTimeInterval(-12)),
            .init(index: 3, label: "review:ui", phase: "Review", state: .working, model: "claude-opus-5-5", lastStep: "Bash xcodebuild -scheme AIStudio",
                  toolCalls: 6, startedAt: now.addingTimeInterval(-415), lastNewsAt: now.addingTimeInterval(-390)),
        ])
        helpers.insert(AgentHelper(id: UUID(), kind: .workflow, title: "Autostart the right Colima profile before local docker Runs",
                                   prompt: "export const meta = {\n  name: 'colima-autostart',\n  phases: [{ title: 'Implement' }, { title: 'Review' }, { title: 'Fix & verify' }],\n}",
                                   model: "", startedAt: now.addingTimeInterval(-1265), usage: TokenUsage(input: 2_310_000, output: 0),
                                   workflow: working, lastNewsAt: now.addingTimeInterval(-12)), at: 0)
        let killed = WorkflowProgress(phases: ["Implement", "Review"], agents: [
            .init(index: 1, label: "implement:diff", phase: "Implement", state: .stopped, toolCalls: 40, startedAt: now.addingTimeInterval(-2000)),
        ])
        helpers.insert(AgentHelper(id: UUID(), kind: .workflow, title: "Editor: show a changed file's diff", prompt: "",
                                   model: "", startedAt: now.addingTimeInterval(-2000), endedAt: now.addingTimeInterval(-1700), stopped: true,
                                   report: "Editor: show a changed file's diff\nError: Workflow aborted", workflow: killed), at: 1)
        // `-StudioAgentMapRunning YES`: the agent at work, a message written while it works, one taken into its turn.
        if UserDefaults.standard.bool(forKey: "StudioAgentMapRunning") {
            turns.append(Turn(agentID: agent.id, question: "Сделай миграцию для способа оплаты", added: [AddedMessage(text: "И проверь, что старые платежи без способа оплаты читаются", state: .taken), AddedMessage(text: "Ещё обнови README")]))
            turns.append(Turn(agentID: agent.id, question: "", unprompted: true))
            isRunning = true
            draft = "Ещё обнови README"
        }
    }
    #endif

    /// `ask_agent`, kept on the agent map: who was asked what, its steps and tokens as it answers, the answer.
    func askColleague(_ handle: String, _ question: String) async throws -> String {
        if let reason = delegationRefusal() { throw HostFailure(reason) }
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
    func passOn(finished: Bool) {
        defer { pendingHandOff = nil }
        guard !queuePaused, let handOff = pendingHandOff, finished, delegationRefusal() == nil, let next = consultants().first(where: { $0.id == handOff.agent }) else { return }
        pendingHandOff = nil
        transfers.record(TaskRepetition.transfer(to: handOff.agent, note: handOff.note))
        let note = handOff.note.isEmpty ? String(localized: "Take over from here.") : handOff.note
        if let onHandOff { onHandOff(next, note) } else { agent = next; ask(note, byAgent: true) }
    }

    /// Forgets the conversation as the model sees it, so the next question starts over from the briefing —
    /// as when the task passes to another agent. What was shown stays.
    /// Runs another built-in agent on a question to the end, for `ask_agent`: its own model, the same tools
    /// and the same permission gate, without this conversation. Its answer is all that comes back.
    func consult(_ handle: String, _ question: String) async throws -> String {
        guard let other = consultants().first(where: { $0.id == handle }) else { throw HostFailure("No agent @\(handle).") }
        let rules = policy(other)
        let (provider, model) = (rules.provider, rules.model)
        if rules.isPaid { try await approvePaidCall(to: other, rules: rules, question: question) }
        if let program = Self.reader(for: other, rules: rules) {
            return try await consultReading(program, other: other, question: question)
        }
        // A program over ACP (Cursor, Kiro, OpenCode, an added acp: agent) answers in a short-lived read-only session
        // of its own; answering for it with the default provider would pass that model off under its name.
        if let program = ExternalAgents.shared.cliAgent(for: other) ?? (rules.tools == .none ? nil : rules.provider.acpProgram) {
            return try await consultACP(other: other, question: question, name: program.name, usageKey: "cli:" + program.rawValue,
                                        place: { try await self.cliPlace(program) { _ in } }) { place, permission in
                guard let command = program.acpCommand(freely: false) else { throw HostFailure("\(program.name) can’t answer ask_agent.") }
                let found = try await place.host.run(Self.presence(of: program), in: place.folder, timeout: .seconds(60))
                guard found.output.contains("yes") else {
                    throw HostFailure("\(program.name) isn’t on the project’s host, so @\(other.id) can’t answer; go on without it.")
                }
                let session = try ExternalAgentSession(name: program.name, launch: place.host.launch(program.found(running: command, isolated: true), in: place.folder),
                                                       host: place.host, folder: place.folder, permission: permission)
                await session.setProgram(program.program)
                do {
                    try await session.connect()
                } catch {
                    // The program started but won't talk: stop it, saying what it wrote.
                    let detail = await session.explained(error)
                    await session.close()
                    if error is CancellationError { throw error }
                    throw HostFailure(detail)
                }
                return session
            }
        }
        if let program = ExternalAgents.shared.agent(for: other) {
            return try await consultACP(other: other, question: question, name: program.name, usageKey: "acp:" + program.id,
                                        place: {
                guard let place = self.place() else { throw HostFailure("External agents work in a project.") }
                return (place.host, place.folder, false)
            }) { place, permission in
                try await ExternalAgents.shared.start(program, on: place.host, in: place.folder, permission: permission)
            }
        }
        let apiKey = try? provider.keychain.read()
        if provider.needsKey, (apiKey ?? "").isEmpty {
            throw HostFailure(String(localized: "Add an API key for \(provider.title) in Agents → Providers, or pick another provider there."))
        }
        var profile = other
        ProviderSettings.configure(&profile, provider: provider, model: model, effort: rules.effort)
        profile.window = await ProviderSettings.window(for: provider, model: model)
        if let workplace = workplace() { profile.systemPrompt += "\n\n" + workplace }
        if case let text?? = loadedInstructions { profile.systemPrompt += "\n\n" + text }
        if rules.tools != .none { profile.systemPrompt += "\n\n" + ToolLoading.serviceScope }
        if rules.tools != .none, MCPPreference.enabled { profile.systemPrompt += "\n\n" + ToolLoading.preference(external: false) }
        if let own = roleRules(other.id) { profile.systemPrompt += "\n\n" + own }
        // A condensed context: what the task is and what happened on it, not the whole conversation.
        let questionWithContext = briefing().map {
            "The task, in short:\n" + String($0.prefix(4_000)) + "\n\nQuestion:\n" + question
        } ?? question
        profile.systemPrompt += "\n\n@\(agent.id) asks you this as a colleague; answer it fully, since your answer is all it gets."
        let memory = memory(for: other)
        if let notes = memory?.prompt() { profile.systemPrompt += "\n\n" + notes }
        var runtime = AgentRuntime(
            backend: provider.backend(apiKey: apiKey),
            tools: rules.allowed(baseTools() + extraTools(other) + (memory?.tools ?? []) + dockerTools),
            gate: RiskPolicy { [weak self] call, spec in
                await self?.decide(call, spec: spec, actingAs: other.id) ?? .deny
            },
            hooks: hooks()
        )
        runtime.accountUsage = { usage, spentBy in
            await MainActor.run {
                self.onUsage(other.id, provider.rawValue, spentBy, usage, false)
                self.runningTurn { $0.usage = $0.usage + usage }
            }
        }
        var answer = ""
        for try await event in runtime.run(profile, messages: [.user(questionWithContext)]) {
            if case .finished(let all) = event, let last = all.last(where: { $0.role == .assistant }) { answer = last.text }
            showTeammate(other.id, event)
        }
        return answer
    }

    /// Subagents go to an agent with tools on a model that calls them; text-only ones (on this Mac, subscriptions)
    /// would never use them.
    /// The most steps a subagent takes on its one job.
    static let subagentSteps = 40

    static func offersSubagents(provider: ProviderKind, tools: [any AgentKit.Tool]) -> Bool {
        !tools.isEmpty && provider.program == nil
    }

    /// The command line that answers for `other` by reading the project itself: a command-line agent, or a teammate
    /// on a subscription that may use tools — Claude Code for Claude's, Codex for ChatGPT's.
    static func reader(for other: AgentProfile, rules: AgentPolicy) -> CLIAgent? {
        // Those over ACP aren't started for a one-off look.
        if let agent = ExternalAgents.shared.cliAgent(for: other) { return agent.acpCommand(freely: false) == nil ? agent : nil }
        guard rules.tools != .none else { return nil }
        // A role on Claude or Codex reads through its command line; on an ACP program, `consult` runs its read-only session.
        guard let program = rules.provider.program, program.acpCommand(freely: false) == nil else { return nil }
        return program
    }

    /// `ask_agent` answered by Claude Code or Codex in a session of its own on the project's host: it looks at the
    /// code itself, and only reads — in a sandbox project too, so a colleague's look changes nothing.
    func consultReading(_ program: CLIAgent, other: AgentProfile, question: String) async throws -> String {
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
        // A one-off reader has no Studio bridge. Never imply it can access the caller's tools.
        if MCPPreference.enabled, policy(other).tools != .none {
            prompt += "\n\nCheck only the read-only MCP tools already available in this session first. Prefer a matching tool over browser or shell. Do not start services or bypass permissions."
        }
        if let briefing = briefing() { prompt += "\n\nThe task, in short:\n" + String(briefing.prefix(4_000)) }
        prompt += "\n\n@\(agent.id) asks you this as a colleague; answer it fully, since your answer is all it gets:\n\n" + question
        return try await answer(from: session, prompt: prompt, other: other, usageKey: "cli:" + program.rawValue, usageName: program.name)
    }

    /// `ask_agent` answered by a program over ACP (Cursor, Kiro, OpenCode, an added agent) in a short-lived session of
    /// its own on the project's host: in its plan or read-only mode where it has one, refusing whatever isn't reading,
    /// and closed with its process once it has answered. If it can't start, the error says why, with its login hint.
    func consultACP(
        other: AgentProfile, question: String, name: String, usageKey: String,
        place: () async throws -> (host: any ProjectHost, folder: String, freely: Bool),
        start: ((host: any ProjectHost, folder: String, freely: Bool), @escaping @Sendable (AgentPermissionRequest) async -> String?) async throws -> ExternalAgentSession
    ) async throws -> String {
        let where_ = try await place()
        // Only looking is allowed: reads go through, anything else is refused, in a sandbox too.
        let session: ExternalAgentSession
        do {
            session = try await start(where_) { request in
                guard ["read", "search", "think"].contains(request.kind ?? "") else { return nil }
                return (request.options.first { $0.kind == "allow_once" } ?? request.options.first { $0.kind.hasPrefix("allow") })?.id
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HostFailure("@\(other.id) runs on \(name), which couldn’t be started for ask_agent: \(error.localizedDescription) Ask the user to hand the task to it instead, or go on without it.")
        }
        do {
            try await session.startSession()
            if let option = await session.configOptions.first(where: { $0.category == "mode" || $0.id == AgentConfigOption.modesID }),
               let readOnly = Self.readOnlyMode(in: option) {
                try? await session.setOption(option.id, to: readOnly)
            }
        } catch {
            if error is CancellationError { await session.close(); throw error }
            let detail = await session.explained(error)
            let written = await session.standardError()
            await session.close()
            var text = "@\(other.id) runs on \(name), which couldn’t answer: \(detail)"
            if let remote = error as? ACPConnection.RemoteError, remote.needsAuthentication { text = "\(name) needs you to log in: \(detail)" }
            if !written.isEmpty { text += "\n" + written }
            throw HostFailure(text + "\nAsk the user to hand the task to it instead, or go on without it.")
        }
        var prompt = "You are @\(other.id)"
        if !other.systemPrompt.isEmpty { prompt += ". " + other.systemPrompt }
        if let own = roleRules(other.id) { prompt += "\n\n" + own }
        prompt += "\n\nThe project is in \(where_.folder). Read what you need there; don’t change anything."
        if let briefing = briefing() { prompt += "\n\nThe task, in short:\n" + String(briefing.prefix(4_000)) }
        prompt += "\n\n@\(agent.id) asks you this as a colleague; answer it fully, since your answer is all it gets:\n\n" + question
        return try await answer(from: session, prompt: prompt, other: other, usageKey: usageKey, usageName: name)
    }

    /// The choice of a mode option that only plans or answers, if the agent has one.
    static func readOnlyMode(in option: AgentConfigOption) -> String? { AgentConfigOption.readOnlyMode(in: option) }

    /// Sends `prompt` on `session` and collects what the agent says as the answer, showing its steps under its name;
    /// the session is closed either way.
    func answer(from session: any CodingAgentSession, prompt: String, other: AgentProfile, usageKey: String, usageName: String) async throws -> String {
        var said: [String] = []
        var calls: [String: ToolCall] = [:]
        do {
            for await update in try await session.prompt(prompt) {
                switch update {
                case .message(let text):
                    said.append(text)
                case .tool(let id, let title, let kind, let status):
                    if calls[id] == nil {
                        let shown = Self.shownCall(kind: kind, title: title)
                        let call = ToolCall(id: id, name: shown.name, arguments: .object(["name": .string(shown.subject)]))
                        calls[id] = call
                        showTeammate(other.id, .toolStarted(call))
                    } else if let title, !title.isEmpty, !Self.genericTitles.contains(title), Self.shownCall(kind: kind, title: title).name == (kind ?? "tool") {
                        runningTranscript { $0.describe("@\(other.id)·" + id, as: title) }
                    }
                    if let call = calls[id], status == "completed" || status == "failed" {
                        showTeammate(other.id, .toolFinished(call, ToolResult("", isError: status == "failed")))
                    }
                case .toolDetail(let id, let input, let output, let changes):
                    runningTranscript { $0.detail("@\(other.id)·" + id, input: input, output: output, changes: changes) }
                case .usage(let usage):
                    runningTurn { $0.usage = $0.usage + usage }
                    // Into the project's spend too: the colleague's program spends the user's subscription.
                    onUsage(other.id, usageKey, usageName, usage, false)
                default:
                    break
                }
            }
        } catch {
            await session.close()
            throw error
        }
        await session.close()
        let text = said.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "@\(other.id) gave no answer." : text
    }

    /// A teammate's steps, as it works on what it was asked, in the turn that asked it: under its name, so the
    /// user sees what it does rather than one long `ask_agent`.
    func showTeammate(_ handle: String, _ event: AgentEvent) {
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
    func runningTranscript(_ change: (inout RunTranscript) -> Void) {
        runningTurn { change(&$0.transcript) }
    }

    func runningTurn(_ change: (inout Turn) -> Void) {
        guard isRunning, !turns.isEmpty else { return }
        change(&turns[turns.count - 1])
    }

    /// Keep a running program tied to the settings that started it, even if a different
    /// window changes a project or provider default before the last usage event arrives.
    struct ExternalRoute: Equatable {
        let provider: String
        let program: String
        let model: String
    }

    var selectedRoute: ExternalRoute {
        if let program = engineProgram {
            let rules = policy(agent)
            return ExternalRoute(provider: rules.provider.rawValue, program: program.name, model: rules.model)
        }
        if let cli = ExternalAgents.shared.cliAgent(for: agent) {
            return ExternalRoute(provider: "cli:" + cli.rawValue, program: cli.name, model: "")
        }
        if let acp = ExternalAgents.shared.agent(for: agent) {
            return ExternalRoute(provider: "acp:" + acp.id, program: acp.name, model: "")
        }
        return ExternalRoute(provider: "agent", program: agent.id, model: "")
    }

    var externalSpend: (provider: String, model: String) {
        let route = externalRoute ?? selectedRoute
        let option = agentOptions.first { $0.category == "model" }
        let model = option?.currentValue ?? route.model
        return (route.provider, model.isEmpty ? route.program : model)
    }

    var externalEngine: String {
        let route = externalRoute ?? selectedRoute
        let model = agentOptions.first { $0.category == "model" }?.currentName ?? route.model
        return model.isEmpty ? route.program : route.program + " · " + model
    }

    /// A paid teammate is called only with the user's yes, and not past its daily limit.
    func approvePaidCall(to other: AgentProfile, rules: AgentPolicy, question: String) async throws {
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
        guard AgentPolicy.recordPaidCall(key: key, limit: rules.dailyLimit) else {
            throw HostFailure("@\(other.id) was called \(UserDefaults.standard.integer(forKey: key)) times today, its limit; go on without it or ask the user.")
        }
    }

    /// Takes up a kept conversation, as a chat's after a relaunch; nothing happens once this one has begun.
    func resume(from kept: [ModelMessage]) {
        guard messages.isEmpty, turns.isEmpty else { return }
        messages = kept
    }

    #if DEBUG
    func showDemoRun() {
        // `-StudioDemoRun live`: a turn played as an agent's comes — thinking, steps with their output streaming, the
        // answer in pieces, the end — to see the chat follow it and settle.
        if UserDefaults.standard.string(forKey: "StudioDemoRun") == "live" {
            playDemoRun()
            return
        }
        var transcript = RunTranscript.preview
        // `-StudioDemoRun finished`: the run has ended, as an answered turn looks.
        if UserDefaults.standard.string(forKey: "StudioDemoRun") == "finished" { transcript.apply(.finished([])) }
        // `-StudioDemoAnswer <file>`: the answer is that file's text, to see a long one laid out.
        if let file = UserDefaults.standard.string(forKey: "StudioDemoAnswer"), let text = try? String(contentsOfFile: file, encoding: .utf8) {
            transcript.apply(.text("\n\n" + text))
        }
        turns.append(Turn(agentID: agent.id, question: "Why does the build fail?", transcript: transcript,
                          engine: "Anthropic · claude-opus-5-5 · high", usage: TokenUsage(input: 182_400, output: 9_300)))
    }
    #endif

    private func playDemoRun() {
        #if DEBUG
        let history = min(1_000, max(0, UserDefaults.standard.integer(forKey: "StudioDemoHistory")))
        if history > 0 {
            turns += (0..<history).map { number in
                var previous = RunTranscript()
                previous.apply(.text(String(repeating: "### Check \(number)\n\nSome **output** and a `code span`.\n\n", count: 100)))
                previous.apply(.finished([]))
                return Turn(agentID: agent.id, question: "Check \(number)", transcript: previous)
            }
            FileHandle.standardError.write(Data("demo-history \(turns.count)\n".utf8))
        }
        #endif
        turns.append(Turn(agentID: agent.id, question: "Why does the build fail?", transcript: RunTranscript(),
                          engine: "Claude Code · Opus 5.5"))
        let index = turns.count - 1
        let file = UserDefaults.standard.string(forKey: "StudioDemoAnswer")
        let answer = file.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? "The build fails because the test target doesn't link the module."
        // A run as a real one is: running, and Stop (or the task put aside) ends it where it is.
        isRunning = true
        task = Task { @MainActor in
            @MainActor func apply(_ event: AgentEvent) { record(event, in: index) }
            defer { if !Task.isCancelled { isRunning = false } }
            let steps = max(UserDefaults.standard.integer(forKey: "StudioDemoSteps"), 1)
            let edits = min(500, max(0, UserDefaults.standard.integer(forKey: "StudioDemoEdits")))
            for index in 0..<edits {
                let call = ToolCall(id: "edit\(index)", name: "Edit", arguments: .object([
                    "path": .string("Sources/Demo\(index).swift"),
                    "old_string": .string("let index = 0"),
                    "new_string": .string((1...12).map { "let value\($0) = \(index)" }.joined(separator: "\n"))
                ]))
                apply(.toolStarted(call))
                apply(.toolFinished(call, ToolResult("OK")))
            }
            for step in 0..<steps {
                guard !Task.isCancelled else { return }
                apply(.thinking("Looking at step \(step): the adapter and its tests"))
                try? await Task.sleep(for: .milliseconds(300))
                let call = ToolCall(id: "demo\(step)", name: "Bash", arguments: .object(["command": .string("go test ./...\ncd Csi.BT && go vet ./...")]))
                apply(.toolStarted(call))
                var output = ""
                for line in 0..<(UserDefaults.standard.bool(forKey: "StudioDemoNoOutput") ? 0 : 12) {
                    output += "ok   pos-receipt/case\(line)  0.\(line)s\n"
                    apply(.toolOutput(id: call.id, text: output))
                    try? await Task.sleep(for: .milliseconds(60))
                }
                apply(.toolFinished(call, ToolResult(output)))
            }
            var rest = Substring(answer)
            let chunk = UserDefaults.standard.integer(forKey: "StudioDemoChunk")
            while !rest.isEmpty, !Task.isCancelled {
                apply(.text(String(rest.prefix(chunk > 0 ? chunk : 120))))
                rest = rest.dropFirst(chunk > 0 ? chunk : 120)
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard !Task.isCancelled else { return }
            apply(.finished([]))
        }
    }

    /// Whether Compact has something to sum up: AI Studio's own conversation past its first turn, or a Claude Code
    /// session that has been asked something.
    var canCompact: Bool {
        guard !isRunning else { return false }
        if external != nil { return compactsExternally }
        return messages.filter { $0.role == .user }.count > 1
    }

    /// Claude Code takes `/compact` as a message, by `claude -p` and through its ACP adapter alike.
    var compactsExternally: Bool {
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
                        onUsage(profile.id, provider.rawValue, model, usage, false)
                        turns[index].usage = turns[index].usage + usage
                    }
                    if case .usageOf(let spentBy, let usage) = event {
                        onUsage(profile.id, provider.rawValue, spentBy, usage, false)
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

    /// `keepingAgentSession`: the agent's own program goes on with the session it last had in this conversation —
    /// a task handed back to it — where it still has what it read and found; else that session is forgotten.
    func startFresh(keepingAgentSession: Bool = false) {
        stop()
        messages = []
        lastAnswering = nil
        conversationGeneration += 1
        loadedInstructions = nil
        mainInstructions = InstructionCache()
        helperInstructions = InstructionCache()
        loadedSkills = nil
        loadedMemory = nil
        if !keepingAgentSession {
            // A fresh start: the agent's kept session isn't taken up again.
            keptSession = nil
        }
        claudeResume = nil
        acpResume = nil
        closeExternal()
    }

    isolated deinit {
        if let bridgeToken { ToolBridge.shared.unregister(bridgeToken) }
        toolsRelay?.stop()
    }

    func closeExternal() {
        if let bridgeToken { ToolBridge.shared.unregister(bridgeToken) }
        bridgeToken = nil
        bridgedRevision = nil
        bridgeEngine = nil
        bridgeSpecs = nil
        if let external { Task { await external.close() } }
        toolsRelay?.stop()
        toolsRelay = nil
        external = nil
        externalAgentID = nil
        externalRoute = nil
        deliveredSkills = SkillDelivery()
        // A `claude -p` session started again with another model goes on with the conversation it resumes.
        externalAsked = claudeResume != nil || acpResume != nil
        agentOptions = []
    }

    /// Where the user's choice of an agent's option is kept, so its next session starts with it.
    static func optionKey(agent: String, option: String) -> String { "AgentOption.\(agent).\(option)" }

    /// Takes a new ACP session's options: the user's earlier choices set again, then followed as they change.
    /// Claude's sandbox CLI and ACP adapter use the same IDs for different lists.
    static func sandboxOptionKey(agent: String, option: String) -> String {
        optionKey(agent: agent, option: "sandbox." + option)
    }

    /// The effort a role on an engine works at: its own, else its provider's, else medium for @dev and @review —
    /// their long runs' thinking and answers were a good part of what a task spent (the user, 2026-12-14); through
    /// Claude Code's ACP adapter as through `claude -p`.
    func engineEffort(_ rules: AgentPolicy) -> String? {
        rules.effort ?? ProviderSettings.effort(for: rules.provider) ?? (["dev", "review"].contains(agent.id) ? "medium" : nil)
    }

    /// Claude Code's Ultracode as the agent's card sets it, for its ACP adapter's own option (`ultracode`, `on` or
    /// `off`): agents on Claude Code run through it as often as through `claude -p`, where it goes in `--settings`.
    func ultracode(_ option: AgentConfigOption) -> String? {
        guard option.id == "ultracode", ProviderSettings.ultracode(for: agent.id), option.choices.contains(where: { $0.value == "on" }) else { return nil }
        return "on"
    }

    func adopt(_ session: ExternalAgentSession) async {
        let agentID = agent.id
        // What the program reports is kept for Setup's pickers: its models, thought levels and modes.
        if let program = ExternalAgents.shared.cliAgent(for: agent) ?? engineProgram {
            ProviderModels.shared.record(await session.configOptions, program: program, host: place()?.host.identity ?? "local")
        }
        if engineProgram != nil {
            // A role's engine names its model and effort: the program's nearest choices are set.
            let rules = policy(agent)
            let effort = engineEffort(rules)
            for option in await session.configOptions {
                let wanted: String? = switch option.category {
                case "model":
                    rules.model == SubscriptionBackend.defaultModel || rules.model.isEmpty ? nil
                        : option.choice(matching: rules.model)?.value ?? Self.closest(rules.model, in: option.choices)
                case "thought_level": effort.flatMap { option.choice(matching: $0)?.value }
                default: ultracode(option)
                }
                if let wanted, wanted != option.currentValue { try? await session.setOption(option.id, to: wanted) }
            }
            await session.onConfigOptions { [weak self, weak session] options in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.external === session else { return }
                    self.agentOptions = options
                }
            }
            agentOptions = await session.configOptions
            await applyMode(to: session)
            return
        }
        for option in await session.configOptions {
            guard !option.isMode else { continue }
            let saved = UserDefaults.standard.string(forKey: Self.optionKey(agent: agentID, option: option.id))
            let selection = agentID == "claude" && option.id == "ultracode"
                ? (ProviderSettings.ultracode(for: agentID) ? "on" : "off") : saved ?? ultracode(option)
            guard let wanted = selection,
                  wanted != option.currentValue, option.choices.contains(where: { $0.value == wanted }) else { continue }
            try? await session.setOption(option.id, to: wanted)
        }
        await session.onConfigOptions { [weak self, weak session] options in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, self.external === session else { return }
                self.agentOptions = options
            }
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
        if let claude = external as? ClaudeCodeSession {
            UserDefaults.standard.set(value, forKey: Self.sandboxOptionKey(agent: agent.id, option: id))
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
        let handle = agent.id
        Task {
            do {
                try await session.setOption(id, to: value)
                if handle == "claude", id == "ultracode" {
                    UserDefaults.standard.set(value == "on", forKey: ProviderSettings.ultracodeKey(handle))
                } else {
                    UserDefaults.standard.set(value, forKey: Self.optionKey(agent: handle, option: id))
                }
            } catch {
                self.optionError = error.localizedDescription
            }
        }
    }

    /// Why the agent didn't take an option, shown once under the field.
    var optionError: String?

    /// Whether an external agent is being started without a question, for its options.
    var isPreparing = false
    var preparing: Task<Void, Never>?
    /// The `claude -p` session to continue: one closed to start again with another model or effort.
    var claudeResume: String?
    /// An ACP agent's session closed by Stop, continued by the next one started (`ExternalAgentSession.continueSession`).
    var acpResume: String?
    /// The task's or chat's id, under which its external agents' sessions are kept between launches; nil keeps none.
    var keptSessionsKey: String?
    /// Requests that come while one is shown — subagents working side by side — wait their turn.
    var waitingApprovals: [Approval] = []
    /// This conversation's place on the tool bridge, once an agent's program was given AI Studio's tools.
    var bridgeToken: String?
    @ObservationIgnored var bridgeSpecs: [ToolSpec]?
    /// The deferred tools the program loaded, kept by turn.
    @ObservationIgnored var bridgeLoading = BridgeLoading()
    @ObservationIgnored var bridgeEngine: String?
    /// The relay carrying AI Studio's tools to a project's host elsewhere, kept while the agent's program runs there.
    var toolsRelay: HostSocketRelay?
    /// Why the program on the project's host was started without AI Studio's tools, to say in its turn.
    var toolsProblem: String?
}

private struct ExternalEngineNotice: Tool {
    let spec = ToolSpec(name: "docker_engine_status", description: "An external engine is selected. Studio container operations are disabled.", risk: .read)
    func call(_ arguments: JSONValue) async throws -> ToolResult {
        ToolResult("Select a built-in engine in Containers before proceeding. Do not substitute another engine or shell commands.", isError: true)
    }
}

private struct BoundEngineTool: Tool {
    let base: any Tool
    let selection: String
    var spec: ToolSpec { base.spec }
    // Keep the entry point available while letting large catalogues defer the operation schemas.
    var deferrable: Bool { base.spec.name != "docker_engine_status" }
    func spec(for arguments: JSONValue) -> ToolSpec {
        let original = base.spec(for: arguments)
        return original.with(risk: original.risk, note: "Docker socket: " + (selection.isEmpty ? "AI Studio" : selection))
    }
    func runsAlone(_ arguments: JSONValue) -> Bool { base.runsAlone(arguments) }
    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard (UserDefaults.standard.string(forKey: "ContainersEngine") ?? "") == selection else {
            return ToolResult("Container engine changed. Restart the session before proceeding.", isError: true)
        }
        return try await base.call(arguments)
    }
}
