import AgentClients
import ImageIO
import AgentKit
import Orchestration
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// Whether each agent's program is on this Mac, looked up once per run; installed from here with its vendor's
/// installer.
@MainActor @Observable
final class SubscriptionPrograms {
    static let shared = SubscriptionPrograms()
    private(set) var installed: [CLIAgent: Bool] = [:]
    private(set) var installing: CLIAgent?
    private(set) var problems: [CLIAgent: String] = [:]
    private var asked: Set<CLIAgent> = []

    func check(_ agent: CLIAgent) {
        guard asked.insert(agent).inserted else { return }
        Task { installed[agent] = await agent.isInstalled() }
    }

    func check(_ program: SubscriptionBackend.Program) { check(program.agent) }

    /// Runs the installer; once the program is there, Terminal opens it to sign in.
    func install(_ agent: CLIAgent) {
        guard installing == nil else { return }
        installing = agent
        problems[agent] = nil
        Task {
            defer { installing = nil }
            do {
                try await agent.install()
                installed[agent] = await agent.isInstalled()
                if installed[agent] == true { await signIn(agent) } else { problems[agent] = String(localized: "Installed, but not found where it should be.") }
            } catch {
                problems[agent] = error.localizedDescription
            }
        }
    }

    /// The program in Terminal, where it signs in with the user's own account; AI Studio never sees it.
    func signIn(_ agent: CLIAgent) async {
        guard let path = await agent.path(), let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.open([URL(filePath: path)], withApplicationAt: terminal, configuration: configuration)
    }
}

/// Under the message field when the agent's program isn't on this Mac: install it with its vendor's installer —
/// no Node, no editor — then sign in.
struct AgentProgramInstall: View {
    let agent: CLIAgent
    let programs: SubscriptionPrograms

    var body: some View {
        HStack(spacing: 8) {
            Label("\(agent.name) isn’t on this Mac", systemImage: "exclamationmark.triangle")
                .foregroundStyle(StudioColor.failure)
            if programs.installing == agent {
                ProgressView().controlSize(.small)
                Text("Installing…").foregroundStyle(.secondary)
            } else {
                Button("Install \(agent.name)") { programs.install(agent) }
                    .disabled(programs.installing != nil)
                    .help("Runs \(agent.name)’s own installer — the program goes to your home folder — then Terminal opens it to sign in")
            }
            if let problem = programs.problems[agent] {
                Text(verbatim: problem).foregroundStyle(StudioColor.failure).lineLimit(1).help(problem)
            }
        }
        .font(.caption.weight(.semibold))
    }
}

/// Who answers and on which model, under the message field: the agents, and every provider with a key, each
/// with its model. A model picked here becomes the agent's own; a project team's agents keep their team's.
struct AgentAndModelMenu: View {
    let session: AgentSession
    let agents: [AgentProfile]
    @AppStorage private var providerID: String
    @AppStorage private var modelID: String
    @AppStorage private var effort: String
    @AppStorage(ProviderSettings.providerKey) private var commonProviderID = ProviderKind.openAI.rawValue
    @Environment(\.openWindow) private var openWindow
    private let models = ProviderModels.shared

    init(session: AgentSession, agents: [AgentProfile]) {
        self.session = session
        self.agents = agents
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(session.agent.id))
        _modelID = AppStorage(wrappedValue: "", ProviderSettings.agentModelKey(session.agent.id))
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(session.agent.id))
    }

    /// Where a choice made here is kept; nil follows where the agent's engine comes from now.
    @State private var savesTo: EngineSource?

    private var effectiveProvider: ProviderKind { ProviderKind(rawValue: chosenProvider) ?? inherited.provider }

    /// A project team's member: its model and effort are the team's, changed here as in Edit Project → Team.
    private var member: ProjectAgent? { session.teamMember?(session.agent.id) }
    private var policy: AgentPolicy { session.policy(session.agent) }
    private var inProject: Bool { member != nil || session.setProjectEngine != nil }

    /// The levels a choice can be kept at: this chat, the project, everywhere (not for a team's member, the project's).
    private var levels: [EngineSource] {
        [.chat] + (inProject ? [.project] : []) + (member == nil ? [.agent] : [])
    }

    /// Where choices go: the one picked, else the level the engine comes from, else the nearest everlasting one.
    private var target: EngineSource {
        if let savesTo, levels.contains(savesTo) { return savesTo }
        let source = policy.source
        if levels.contains(source) { return source }
        return member != nil ? .project : .agent
    }

    private func engine(at level: EngineSource) -> AgentEngine { session.engine(at: level) }
    private func save(_ engine: AgentEngine, at level: EngineSource) { session.saveEngine(engine, at: level) }

    /// What the agent would run on without the target level: the levels below it.
    private var inherited: AgentPolicy {
        switch target {
        case .chat: session.basePolicy(session.agent)
        case .project: member == nil ? AgentPolicy.standard(session.agent) : {
            var rules = AgentPolicy.standard(session.agent)
            rules.take(AgentEngine.resolve([(.agent, ProviderSettings.agentEngine(session.agent.id))], common: ProviderSettings.commonEngine))
            return rules
        }()
        case .agent, .common: {
            var rules = AgentPolicy.standard(session.agent)
            rules.take(AgentEngine.resolve([], common: ProviderSettings.commonEngine))
            return rules
        }()
        }
    }

    private var chosenProvider: String { engine(at: target).provider }
    private var chosenModel: String { engine(at: target).model }
    private var chosenEffort: String { engine(at: target).effort }

    private func choose(_ provider: String, _ model: String) {
        var engine = engine(at: target)
        engine.provider = provider
        engine.model = model
        save(engine, at: target)
    }

    private func chooseEffort(_ level: String) {
        var engine = engine(at: target)
        engine.effort = level
        save(engine, at: target)
    }

    /// Where a level is, in words.
    private func place(_ level: EngineSource) -> String {
        switch level {
        case .chat: String(localized: "This chat")
        case .project: session.projectName.map { String(localized: "Project \($0)") } ?? String(localized: "This project")
        case .agent: String(localized: "Everywhere for @\(session.agent.id)")
        case .common: String(localized: "Agents → Providers")
        }
    }

    /// Takes the level's choice away, so the agent runs on what is below it.
    private func reset(_ level: EngineSource) {
        save(AgentEngine(), at: level)
        if savesTo == level { savesTo = nil }
    }

    /// Built-in agents and a team's take a model from here; an external agent offers its own.
    private var choosesModel: Bool { StudioAgents.own.contains { $0.id == session.agent.id } || member != nil }

    /// An agent of its own — Claude Code, Codex, an ACP agent — whose model and effort it offers itself.
    private var isExternal: Bool {
        ExternalAgents.shared.cliAgent(for: session.agent) != nil || ExternalAgents.shared.agent(for: session.agent) != nil
    }

    /// The label's model: what the external agent says it runs on, with its thinking level, once it has started.
    private var shownModel: String {
        guard isExternal else {
            let policy = session.policy(session.agent)
            // A subscription's "default" is its program's own choice: said so, with which program.
            var model = displayModel(policy.model, for: policy.provider)
            if policy.model == SubscriptionBackend.defaultModel, let program = policy.provider.program {
                model = String(localized: "\(program.name)’s default")
            }
            // The effort beside it, its own or Settings'.
            let effort = policy.effort ?? ProviderSettings.effort(for: policy.provider)
            return [model, effort].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let options = session.agentOptions
        let model = options.first { $0.category == "model" }?.currentName
        // Claude Code's own default effort goes unsaid; its default model is named so.
        let thinking = options.first { $0.category == "thought_level" && $0.currentValue != ClaudeCodeSession.defaultChoice }?.currentName
        return [model, thinking].compactMap { $0 }.joined(separator: " · ")
    }

    @State private var showsPanel = false
    @State private var agentSearch = ""

    private var matchingAgents: [AgentProfile] {
        let term = agentSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return agents }
        return agents.filter { agent in
            ("@" + agent.id).localizedCaseInsensitiveContains(term)
                || agent.displayName.localizedCaseInsensitiveContains(term)
                || session.policy(agent).model.localizedCaseInsensitiveContains(term)
        }
    }

    private var canChooseAgent: Bool {
        agents.contains { $0.id != session.agent.id }
    }

    var body: some View {
        // Read so the label follows a change made here or in Settings.
        let _ = (providerID, modelID, effort, commonProviderID)
        Button { showsPanel.toggle() } label: {
            ComposerAgentLabel(agentID: session.agent.id, model: shownModel, canChange: canChooseAgent || choosesModel || isExternal,
                               source: choosesModel ? policy.source : .common)
        }
        .buttonStyle(.plain)
        .disabled(session.canStop || !(canChooseAgent || choosesModel || isExternal))
        .popover(isPresented: $showsPanel, arrowEdge: .top) {
            panel
                .disabled(session.canStop)
                .onDisappear { agentSearch = "" }
                .frame(width: 400)
                .task { if choosesModel { models.load(ProviderKind.allCases.filter(\.isReady)) } }
        }
        #if DEBUG
        // `-StudioAgentPanel YES` opens the panel, for screenshots.
        .task { if UserDefaults.standard.bool(forKey: "StudioAgentPanel") { try? await Task.sleep(for: .seconds(2)); showsPanel = true } }
        #endif
        .help(choosesModel && policy.source != .common
              ? Text("Who answers and on which model; type @name to switch agents. The model is set for: \(place(policy.source))")
              : Text("Who answers and on which model; type @name to switch agents"))
    }

    // MARK: The panel

    /// Who answers, then on what: the model, its effort and where the choice is kept, each one control.
    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if canChooseAgent {
                VStack(alignment: .leading, spacing: 2) {
                    panelTitle("Who answers")
                    if agents.count > 5 {
                        TextField("Search agents or models", text: $agentSearch)
                            .textFieldStyle(.roundedBorder)
                            .padding(.bottom, 4)
                    }
                    let results = matchingAgents
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 2) {
                                if results.isEmpty { Text("No matching agents").foregroundStyle(.secondary) }
                                ForEach(results) { agent in agentRow(agent).id(agent.id) }
                            }
                        }
                        .onAppear { proxy.scrollTo(session.agent.id, anchor: .center) }
                    }
                    .frame(height: CGFloat(min(agents.count, 7) * 28 - 2))
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            if choosesModel {
                if canChooseAgent { Divider() }
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                    if levels.count > 1 {
                        GridRow {
                            Text("Applies to").foregroundStyle(.secondary)
                            Picker("Applies to", selection: Binding(get: { target }, set: { savesTo = $0 })) {
                                ForEach(levels, id: \.self) { Text(shortPlace($0)).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    GridRow {
                        Text("Model").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        modelPicker
                    }
                    if !effectiveProvider.efforts.isEmpty {
                        GridRow {
                            Text("Effort").foregroundStyle(.secondary)
                            effortPicker
                        }
                    }
                }
                .font(.callout)
                sourceNote
            }
            if isExternal {
                if choosesModel || canChooseAgent { Divider() }
                externalOptions
            }
        }
        .padding(14)
    }

    private func panelTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.bottom, 2)
    }

    /// An agent to answer: its avatar and handle, what it runs on, a check by the one answering now.
    private func agentRow(_ agent: AgentProfile) -> some View {
        let isCurrent = session.agent.id == agent.id
        let policy = session.policy(agent)
        // An external agent runs on what it chooses itself: its name says which it is.
        let runsOn = agent.model.hasPrefix("cli:") || agent.model.hasPrefix("acp:") ? agent.displayName
            : engineTitle(policy.provider, model: policy.model)
        return Button {
            showsPanel = false
            if !isCurrent { session.agent = agent }
        } label: {
            HStack(spacing: 8) {
                AgentAvatar(agentID: agent.id, size: 20)
                Text(verbatim: "@\(agent.id)").font(.callout.weight(.medium)).lineLimit(1).layoutPriority(1)
                Text(verbatim: runsOn).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if isCurrent { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(.tint) }
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .background(isCurrent ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func displayModel(_ id: String, for kind: ProviderKind) -> String {
        models.models(of: kind).first { $0.id == id }?.name ?? AgentEngineText.modelName(id)
    }

    private func engineTitle(_ kind: ProviderKind, model: String) -> String {
        let provider = kind.programName
        guard !model.isEmpty, model != SubscriptionBackend.defaultModel else { return provider }
        return provider + " · " + displayModel(model, for: kind)
    }

    /// Every ready provider's models in one menu, by provider; what is below first.
    private var modelPicker: some View {
        let current = chosenProvider.isEmpty && chosenModel.isEmpty ? "" : "\(chosenProvider)|\(chosenModel)"
        let ready = ProviderKind.allCases.filter(\.isReady)
        let listed = Set([""] + ready.flatMap { kind in ["\(kind.rawValue)|"] + models.models(of: kind).map { "\(kind.rawValue)|\($0.id)" } })
        return HStack(spacing: 6) {
            Picker("Model", selection: Binding(get: { current }, set: { value in
                let parts = value.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                choose(parts.first ?? "", parts.count > 1 ? parts[1] : "")
            })) {
                Text("\(Text(target == .agent ? "Default" : "As Below")): \(engineTitle(inherited.provider, model: inherited.model))").tag("")
                ForEach(ready) { kind in
                    Section(kind.title) {
                        Text("\(Text("Default")): \(engineTitle(kind, model: ProviderSettings.model(for: kind)))").tag("\(kind.rawValue)|")
                        ForEach(models.models(of: kind)) { model in
                            Text(verbatim: "\(kind.programName) · \(model.name ?? model.id)").tag("\(kind.rawValue)|\(model.id)")
                        }
                    }
                }
                if !listed.contains(current) { Text(verbatim: current.replacingOccurrences(of: "|", with: " · ")).tag(current) }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { SidebarItem.show(.providers, with: openWindow) } label: { Image(systemName: "key") }
                .buttonStyle(.borderless)
                .help("Add a key for another provider")
        }
    }

    private var effortPicker: some View {
        Picker("Effort", selection: Binding(get: { chosenEffort }, set: { chooseEffort($0) })) {
            if let below = inherited.effort ?? ProviderSettings.effort(for: effectiveProvider) {
                Text("\(Text(target == .agent ? "Default" : "As Below")): \(below)").tag("")
            } else {
                Text(target == .agent ? "Default" : "As Below").tag("")
            }
            Divider()
            ForEach(effectiveProvider.efforts, id: \.self) { Text(verbatim: $0).tag($0) }
            if !chosenEffort.isEmpty, !effectiveProvider.efforts.contains(chosenEffort) { Text(verbatim: chosenEffort).tag(chosenEffort) }
        }
        .labelsHidden()
        .fixedSize()
    }

    /// Where the engine comes from now, with the way back to what is below it.
    @ViewBuilder private var sourceNote: some View {
        let policy = policy
        HStack(spacing: 6) {
            Text("Now set in: \(place(policy.source))").foregroundStyle(.secondary)
            if policy.source != .common {
                Button("Reset") { reset(policy.source) }.buttonStyle(.link)
            }
        }
        .font(.caption)
        if policy.effortSource != policy.source, policy.effortSource != .common {
            HStack(spacing: 6) {
                Text("Effort set in: \(place(policy.effortSource))").foregroundStyle(.secondary)
                Button("Reset") {
                    var engine = engine(at: policy.effortSource)
                    engine.effort = ""
                    save(engine, at: policy.effortSource)
                }
                .buttonStyle(.link)
            }
            .font(.caption)
        }
    }

    /// A level in a word, for the segmented control.
    private func shortPlace(_ level: EngineSource) -> LocalizedStringKey {
        switch level {
        case .chat: "This Chat"
        case .project: "This Project"
        case .agent: "Everywhere"
        case .common: "Settings"
        }
    }

    /// What an external agent offers for its session — model, mode, thinking — each a menu, once it has started.
    @ViewBuilder private var externalOptions: some View {
        if let problem = session.optionError {
            Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure)
        }
        if session.agentOptions.isEmpty {
            if session.isPreparing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Starting @\(session.agent.id)…").foregroundStyle(.secondary)
                }
                .font(.callout)
            } else {
                // The agent lists its models, modes and efforts itself, once started: here without a question.
                Button("Show Its Models and Modes", systemImage: "slider.horizontal.3") { session.prepareExternal() }
            }
        } else {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach(session.agentOptions) { option in
                    GridRow {
                        Text(verbatim: option.id == AgentConfigOption.modesID ? String(localized: "Mode") : option.name)
                            .foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Picker(option.name, selection: Binding(get: { option.currentValue }, set: { session.setAgentOption(option.id, to: $0) })) {
                            ForEach(option.choices) { choice in Text(verbatim: choice.name).tag(choice.value) }
                        }
                        .labelsHidden()
                    }
                }
            }
            .font(.callout)
        }
    }
}
