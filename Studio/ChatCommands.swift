import AgentClients
import AgentKit
import Store
import StudioArt
import SwiftUI

/// What a conversation's page gives its slash commands beyond the session: a new conversation of its kind, and its
/// spend. Nil leaves the command out.
struct ChatCommandContext {
    /// `/new`: a new chat; nil where the page has none to start, as a task's conversation.
    var newConversation: (() -> Void)?
    /// `/usage`: this conversation's tokens by agent and model, kept between launches.
    var spend: (() -> [AgentSpend])?
    var recap: ((TaskRecap) -> ChatCommandNote?)?
}

/// What a command shows over the message field once run: what went wrong, what it did, the list of commands, or
/// the conversation's tokens.
enum ChatCommandNote: Equatable {
    case error(String)
    case info(String)
    case help([SlashCommand])
    case usage([AgentSpend])
    case recap(String, TaskStatus, String)
}

/// The slash commands of a conversation — `/new`, `/model`, `/compact`… — run by AI Studio itself, never sent to the
/// agent. Each does what a button or menu under the field does.
@MainActor
enum ChatCommands {
    /// The commands there are here, for the session's agent now.
    static func available(_ session: AgentSession, context: ChatCommandContext) -> [SlashCommand] {
        var commands = [SlashCommand("help", summary: String(localized: "List the commands"))]
        if context.newConversation != nil {
            commands.append(SlashCommand("new", summary: String(localized: "Start a new chat")))
        }
        commands.append(SlashCommand("clear", summary: String(localized: "Forget the conversation so far: the next message starts the agent afresh")))
        if choosesModel(session) || isExternal(session) {
            commands.append(SlashCommand("model", argument: String(localized: "name"),
                                         summary: String(localized: "Switch this conversation to the model you name"),
                                         choices: modelChoices(session)))
        }
        let efforts = effortChoices(session)
        if !efforts.isEmpty {
            commands.append(SlashCommand("effort", argument: String(localized: "level"),
                                         summary: String(localized: "Set how hard the model thinks in this conversation"), choices: efforts))
        }
        commands.append(SlashCommand("mode", argument: String(localized: "mode"),
                                     summary: String(localized: "Switch the mode: manual, accept-edits, plan or auto"),
                                     choices: AgentMode.allCases.map(modeName)))
        commands.append(SlashCommand("compact", summary: String(localized: "Sum the conversation up so the next turns read less")))
        commands.append(SlashCommand("retry", summary: String(localized: "Ask the last question again")))
        if session.workAlone != nil {
            commands.append(SlashCommand("solo", summary: String(localized: "Stop other task agents and disable delegation")))
        }
        commands.append(SlashCommand("stop", summary: String(localized: "Stop the agent")))
        if context.recap != nil {
            commands.append(SlashCommand("summary", summary: String(localized: "Show recent task results locally")))
            commands.append(SlashCommand("status", summary: String(localized: "Show the current task status locally")))
        }
        if context.spend != nil {
            commands.append(SlashCommand("usage", summary: String(localized: "This conversation’s tokens by agent and model")))
        }
        return commands
    }

    /// Runs a command; nil when it did what it should and has nothing to say. `send` asks a question as the field does.
    static func run(_ name: String, argument: String, session: AgentSession, context: ChatCommandContext,
                    commands: [SlashCommand], send: (String, [URL]) -> Void) -> ChatCommandNote? {
        switch name {
        case "help":
            return .help(commands)
        case "new":
            context.newConversation?()
            return nil
        case "clear":
            guard !session.isRunning else { return busy }
            session.startFresh()
            return .info(String(localized: "The next message starts @\(session.agent.id) afresh; the conversation above isn’t sent again."))
        case "model":
            return model(argument, session: session)
        case "effort":
            return effort(argument, session: session)
        case "mode":
            return mode(argument, session: session)
        case "compact":
            if session.isRunning { return busy }
            if session.external != nil, !session.compactsExternally {
                return .error(String(localized: "@\(session.agent.id)’s program can’t compact its conversation."))
            }
            guard session.canCompact else { return .error(String(localized: "Nothing to compact yet.")) }
            session.compact()
            return nil
        case "retry":
            if session.isRunning { return busy }
            let compacting: Set<String> = ["/compact", String(localized: "Compact the conversation")]
            guard let last = session.turns.last(where: { !compacting.contains($0.question) && (!$0.question.isEmpty || !$0.files.isEmpty) }) else {
                return .error(String(localized: "No question asked in this session to ask again."))
            }
            send(last.question, last.files)
            return nil
        case "solo":
            guard argument.isEmpty, let workAlone = session.workAlone else {
                return .error(String(localized: "This command takes no arguments."))
            }
            workAlone()
            return .info(String(localized: "Single agent"))
        case "stop":
            guard session.canStop else { return .error(String(localized: "The agent isn’t working.")) }
            session.stopByUser()
            return nil
        case "summary", "status":
            guard argument.isEmpty else { return .error(String(localized: "This command takes no arguments.")) }
            return context.recap?(name == "summary" ? .summary : .status)
                ?? .info(String(localized: "No saved answers for this task yet."))
        case "usage":
            return .usage(context.spend?() ?? [])
        default:
            return .error(String(localized: "No command /\(name)."))
        }
    }

    private static var busy: ChatCommandNote {
        .error(String(localized: "The agent is working: wait for its turn to end, or /stop it."))
    }

    // MARK: Model

    /// Built-in agents and a team's take a model from AI Studio's providers, as the menu under the field does.
    static func choosesModel(_ session: AgentSession) -> Bool {
        StudioAgents.own.contains { $0.id == session.agent.id } || session.teamMember?(session.agent.id) != nil
    }

    /// Claude Code, Codex, an ACP agent: it offers its own models and efforts.
    static func isExternal(_ session: AgentSession) -> Bool {
        ExternalAgents.shared.cliAgent(for: session.agent) != nil || ExternalAgents.shared.agent(for: session.agent) != nil
    }

    private struct Candidate {
        let provider: ProviderKind
        let id: String
        let name: String?
    }

    /// Every ready provider's listed models, and the one chosen for each in Settings.
    private static func candidates() -> [Candidate] {
        ProviderKind.allCases.filter(\.isReady).flatMap { kind in
            let listed = ProviderModels.shared.models(of: kind).map { Candidate(provider: kind, id: $0.id, name: $0.name) }
            let own = ProviderSettings.model(for: kind)
            return listed.contains { $0.id == own } ? listed : listed + [Candidate(provider: kind, id: own, name: nil)]
        }
    }

    private static func modelChoices(_ session: AgentSession) -> [String] {
        if isExternal(session) {
            return session.agentOptions.first { $0.category == "model" }?.choices.map(\.value) ?? []
        }
        var seen = Set<String>()
        return candidates().map(\.id).filter { seen.insert($0).inserted }
    }

    private static func model(_ typed: String, session: AgentSession) -> ChatCommandNote? {
        let agent = "@" + session.agent.id
        if isExternal(session) {
            guard let option = session.agentOptions.first(where: { $0.category == "model" }) else {
                if !session.isPreparing { session.prepareExternal() }
                return .info(String(localized: "Starting \(agent) to read its models; try again in a moment."))
            }
            guard !typed.isEmpty else {
                return .info(String(localized: "\(agent) runs on \(option.currentName). Its models: \(option.choices.map(\.value).joined(separator: ", "))"))
            }
            switch SlashCommands.pick(typed, among: option.choices, names: { [$0.value, $0.name] }) {
            case .one(let choice):
                session.setAgentOption(option.id, to: choice.value)
                return .info(String(localized: "\(agent) now runs on \(choice.name)."))
            case .ambiguous(let all):
                return .error(String(localized: "“\(typed)” could be \(all.prefix(6).map(\.value).joined(separator: ", ")): name one."))
            case .none:
                return .error(String(localized: "\(agent) has no model “\(typed)”. Its models: \(option.choices.map(\.value).joined(separator: ", "))"))
            }
        }
        guard choosesModel(session) else { return .error(String(localized: "\(agent) doesn’t take a model from here.")) }
        if session.isRunning { return busy }
        let policy = session.policy(session.agent)
        guard !typed.isEmpty else {
            return .info(String(localized: "\(agent) runs on \(policy.provider.title) · \(policy.model). Type /model and a model’s name to switch."))
        }
        ProviderModels.shared.load(ProviderKind.allCases.filter(\.isReady))
        // "/model openrouter qwen…" narrows to one provider.
        var all = candidates()
        var name = typed
        let words = typed.split(separator: " ", maxSplits: 1).map(String.init)
        if words.count == 2, let kind = ProviderKind.allCases.first(where: { $0.rawValue.lowercased() == words[0].lowercased() || $0.title.lowercased().hasPrefix(words[0].lowercased()) }) {
            all = all.filter { $0.provider == kind }
            name = words[1]
        }
        var chosen: Candidate?
        switch SlashCommands.pick(name, among: all, names: { [$0.id, $0.name].compactMap { $0 } }) {
        case .one(let one): chosen = one
        case .ambiguous(let several):
            // The same model on several providers: the one the agent is on now, else the first.
            if Set(several.map(\.id)).count == 1 {
                chosen = several.first { $0.provider == policy.provider } ?? several[0]
            } else {
                let names = several.prefix(6).map { "\($0.provider.title) · \($0.id)" }.joined(separator: ", ")
                return .error(String(localized: "“\(name)” could be \(names): name one, or put the provider first."))
            }
        case .none:
            return .error(String(localized: "No provider with a key lists “\(name)”. Pick it in the menu below, or add the provider’s key in Agents → Providers."))
        }
        guard let chosen else { return nil }
        var engine = session.engine(at: .chat)
        engine.provider = chosen.provider.rawValue
        engine.model = chosen.id
        session.saveEngine(engine, at: .chat)
        return .info(String(localized: "\(agent) now runs on \(chosen.provider.title) · \(chosen.id) in this conversation."))
    }

    // MARK: Effort

    /// The agent's thinking levels: its own for an external agent, else its provider's.
    private static func effortChoices(_ session: AgentSession) -> [String] {
        if let option = session.agentOptions.first(where: { $0.category == "thought_level" }) { return option.choices.map(\.value) }
        guard choosesModel(session), !isExternal(session) else { return [] }
        let efforts = session.policy(session.agent).provider.efforts
        return efforts.isEmpty ? [] : efforts + ["default"]
    }

    private static func effort(_ typed: String, session: AgentSession) -> ChatCommandNote? {
        let agent = "@" + session.agent.id
        if let option = session.agentOptions.first(where: { $0.category == "thought_level" }) {
            guard !typed.isEmpty else {
                return .info(String(localized: "\(agent) thinks at \(option.currentName). Levels: \(option.choices.map(\.value).joined(separator: ", "))"))
            }
            guard let choice = option.choices.first(where: { $0.value.lowercased() == typed.lowercased() || $0.name.lowercased() == typed.lowercased() }) else {
                return .error(String(localized: "\(agent) has no level “\(typed)”. Levels: \(option.choices.map(\.value).joined(separator: ", "))"))
            }
            session.setAgentOption(option.id, to: choice.value)
            return .info(String(localized: "\(agent) now thinks at \(choice.name)."))
        }
        let levels = effortChoices(session)
        guard !levels.isEmpty else { return .error(String(localized: "\(agent)’s model takes no effort setting.")) }
        if session.isRunning { return busy }
        let policy = session.policy(session.agent)
        guard !typed.isEmpty else {
            let now = policy.effort ?? ProviderSettings.effort(for: policy.provider) ?? String(localized: "the model’s default")
            return .info(String(localized: "\(agent) thinks at \(now). Levels: \(levels.joined(separator: ", "))"))
        }
        let level = typed.lowercased()
        guard levels.contains(level) else {
            return .error(String(localized: "\(policy.provider.title) has no level “\(typed)”. Levels: \(levels.joined(separator: ", "))"))
        }
        var engine = session.engine(at: .chat)
        engine.effort = level == "default" ? "" : level
        session.saveEngine(engine, at: .chat)
        return level == "default"
            ? .info(String(localized: "\(agent) thinks at its default effort again in this conversation."))
            : .info(String(localized: "\(agent) now thinks at \(level) in this conversation."))
    }

    // MARK: Mode

    /// A mode's name for typing.
    static func modeName(_ mode: AgentMode) -> String {
        mode == .acceptEdits ? "accept-edits" : mode.rawValue
    }

    private static func mode(_ typed: String, session: AgentSession) -> ChatCommandNote? {
        guard !typed.isEmpty else {
            return .info(String(localized: "The mode is \(String(localized: session.mode.title)). Modes: \(AgentMode.allCases.map(modeName).joined(separator: ", "))"))
        }
        let key = typed.lowercased().replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: " ", with: "-")
        guard let mode = AgentMode.allCases.first(where: { mode in
            [modeName(mode), mode.rawValue.lowercased(), String(localized: mode.title).lowercased().replacingOccurrences(of: " ", with: "-")].contains(key)
                || (mode == .acceptEdits && ["accept", "edits"].contains(key))
        }) else {
            return .error(String(localized: "No mode “\(typed)”. Modes: \(AgentMode.allCases.map(modeName).joined(separator: ", "))"))
        }
        session.mode = mode
        return .info(String(localized: "Mode: \(String(localized: mode.title)) — \(String(localized: mode.summary))."))
    }
}

/// The list of commands over the message field while `/` is typed: each with what it does, the one picked marked.
struct SlashCompletionList: View {
    let completions: [SlashCompletion]
    let picked: Int
    let take: (SlashCompletion) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(completions.enumerated()), id: \.element.id) { index, completion in
                Button { take(completion) } label: {
                    HStack(spacing: 10) {
                        Text(verbatim: completion.title).font(.code()).fontWeight(.medium).lineLimit(1)
                        Text(verbatim: completion.detail).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .background(index == min(picked, completions.count - 1) ? StudioColor.accent.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 4)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .accessibilityLabel("Commands")
    }
}

/// What a command said, over the message field until closed or the next message.
struct ChatCommandNoteView: View {
    let note: ChatCommandNote
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: close) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.borderless)
                .help("Close (Esc)")
                .accessibilityLabel("Close")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    @ViewBuilder private var content: some View {
        switch note {
        case .error(let text):
            Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle") }
                .foregroundStyle(StudioColor.waiting)
        case .recap(let title, let status, let results):
            VStack(alignment: .leading, spacing: 5) {
                Label("From task history · no model request", systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(verbatim: title).lineLimit(2)
                    StatusDot(status: status)
                    Text(status.title).fixedSize()
                }
                if !results.isEmpty {
                    ScrollView { Text(verbatim: results).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 180)
                }
            }
        case .info(let text):
            Label { Text(verbatim: text) } icon: { Image(systemName: "checkmark.circle") }
        case .help(let commands):
            VStack(alignment: .leading, spacing: 4) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    ForEach(commands) { command in
                        GridRow {
                            Text(verbatim: "/" + command.name + (command.argument.map { " <\($0)>" } ?? "")).font(.code())
                            Text(verbatim: command.summary).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Commands run here and aren’t sent to the agent. To send a message that starts with /, begin it with // or a space.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .usage(let spend):
            if spend.isEmpty {
                Text("No tokens spent in this conversation yet.").foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Tokens in this conversation").fontWeight(.semibold)
                        Spacer()
                        GuessedMark(guessed: spend.reduce(0) { $0 + $1.estimatedTokens })
                        Text(verbatim: shortTokens(spend.reduce(0) { $0 + $1.tokens })).monospacedDigit()
                    }
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                        GridRow {
                            Text("Agent")
                            Text("Model")
                            Text("Read").gridColumnAlignment(.trailing)
                            Text("Written").gridColumnAlignment(.trailing)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        ForEach(spend.sorted { $0.tokens > $1.tokens }) { item in
                            GridRow {
                                Text(verbatim: "@" + item.agentID)
                                Text(verbatim: item.model).lineLimit(1).truncationMode(.middle)
                                Text(verbatim: shortTokens(item.inputTokens)).monospacedDigit()
                                Text(verbatim: shortTokens(item.outputTokens)).monospacedDigit()
                            }
                        }
                    }
                }
            }
        }
    }
}
