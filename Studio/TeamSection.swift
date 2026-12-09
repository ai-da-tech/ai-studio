import AgentKit
import Store
import StudioArt
import SwiftUI

/// The project's team in Edit Project: start from a template, then each agent's handle, model, role, tools,
/// price and when the coordinator should call it. Without a team the built-in agents above work as before.
struct TeamSection: View {
    @Bindable var draft: ProjectDraft

    var body: some View {
        Section {
            if draft.team.isEmpty {
                Text("The project works with the built-in agents above. A team gives it a coordinator that holds every task’s conversation and calls the others — each on its own model — when their work comes up.")
                    .foregroundStyle(.secondary)
                templates(title: "Use a Team")
            } else {
                Text("The coordinator calls teammates by what “When to call” says; paid ones only when stuck, and you approve each paid call.")
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button {
                        draft.team.append(ProjectAgent(handle: freeHandle("agent"), role: "", whenToCall: ""))
                    } label: {
                        Label("Add Agent", systemImage: "plus")
                    }
                    templates(title: "Replace with a Template")
                    if draft.team.contains(where: \.hasOwnModel) {
                        Button("Use Settings’ Model for All") {
                            for index in draft.team.indices {
                                draft.team[index].provider = ""
                                draft.team[index].model = ""
                                draft.team[index].effort = nil
                            }
                        }
                        .help("Every agent asks the provider, model and effort chosen in Settings → Providers")
                    }
                    Spacer()
                    Button("Stop Using a Team", role: .destructive) { draft.team = [] }
                        .buttonStyle(.link)
                }
                if let problem = TeamSection.problem(draft.team) {
                    Label { Text(problem) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                }
            }
        } header: {
            Text("Team")
        }
        ForEach($draft.team) { $agent in
            TeamAgentSection(agent: $agent, makeCoordinator: { makeCoordinator(agent.id) }, remove: { draft.team.removeAll { $0.id == agent.id } })
        }
    }

    private func templates(title: LocalizedStringKey) -> some View {
        Menu(title) {
            ForEach(TeamTemplate.allCases) { template in
                Button { draft.team = template.agents } label: {
                    Text(template.title)
                    Text(template.summary)
                }
            }
        }
        .fixedSize()
    }

    private func makeCoordinator(_ id: ProjectAgent.ID) {
        for index in draft.team.indices { draft.team[index].isCoordinator = draft.team[index].id == id }
    }

    private func freeHandle(_ base: String) -> String {
        let taken = Set(draft.team.map(\.handle))
        var handle = base
        var number = 2
        while taken.contains(handle) { handle = "\(base)\(number)"; number += 1 }
        return handle
    }

    /// Why the team can't be saved as it is.
    static func problem(_ team: [ProjectAgent]) -> LocalizedStringKey? {
        guard !team.isEmpty else { return nil }
        if team.filter(\.isCoordinator).count != 1 { return "Pick exactly one coordinator." }
        let handles = team.map(\.handle)
        if handles.contains(where: \.isEmpty) { return "Every agent needs a handle." }
        if Set(handles).count != handles.count { return "Two agents have the same handle." }
        return nil
    }
}

extension TeamTemplate {
    var title: LocalizedStringKey {
        switch self {
        case .single: "One Agent"
        case .trio: "Coordinator, Planner, Reviewer"
        case .ladder: "Ladder of Subagents"
        }
    }

    var summary: LocalizedStringKey {
        switch self {
        case .single: "A coordinator that does everything itself"
        case .trio: "A plan at the start of hard tasks, a review after changes"
        case .ladder: "Planner, architect, a paid specialist for dead ends, free workers for routine"
        }
    }
}

extension ProjectAgent.Tools {
    var title: LocalizedStringKey {
        switch self {
        case .all: "All tools"
        case .readOnly: "Read only"
        case .none: "No tools"
        }
    }
}

extension ProjectAgent.Tier {
    var title: LocalizedStringKey {
        switch self {
        case .free: "Free"
        case .cheap: "Cheap"
        case .standard: "Standard"
        case .paid: "Paid, approved per call"
        }
    }

    var symbol: String {
        switch self {
        case .free: "gift"
        case .cheap: "tortoise"
        case .standard: "circle"
        case .paid: "creditcard"
        }
    }
}

/// One teammate as a group of the form: its header with the handle, then one setting a row.
private struct TeamAgentSection: View {
    @Binding var agent: ProjectAgent
    let makeCoordinator: () -> Void
    let remove: () -> Void
    /// Settings' provider, watched so "As in Settings" names the one chosen there now, even with the sheet open.
    @AppStorage(ProviderSettings.providerKey) private var commonProviderID = ProviderKind.openAI.rawValue
    /// Bumped when Settings change a model, so the model's hint follows.
    @State private var settingsChanged = 0

    var body: some View {
        Section {
            TextField("Handle", text: Binding(get: { agent.handle }, set: { agent.handle = ProjectAgent.handle(from: $0) }), prompt: Text(verbatim: "planner"))
            Picker("Provider", selection: $agent.provider) {
                Text("As in Settings: \(ProviderSettings.provider.title)").tag("")
                Divider()
                ForEach(ProviderKind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
            }
            TextField("Model", text: $agent.model, prompt: Text(verbatim: modelPrompt))
            EffortPicker(provider: ProviderKind(rawValue: agent.provider) ?? ProviderSettings.provider,
                         effort: Binding(get: { agent.effort ?? "" }, set: { agent.effort = $0.isEmpty ? nil : $0 }), labeled: true)
            if !agent.isCoordinator {
                TextField("When to call", text: $agent.whenToCall, prompt: Text("When the coordinator should call it"))
            }
            Picker("Tools", selection: $agent.tools) {
                ForEach(ProjectAgent.Tools.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Price", selection: $agent.tier) {
                ForEach(ProjectAgent.Tier.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
            if agent.tier == .paid {
                Stepper("At most \(agent.dailyLimit) calls a day", value: $agent.dailyLimit, in: 1...100)
            }
            LabeledContent("$ per 1M tokens") {
                HStack(spacing: 6) {
                    Text("in").foregroundStyle(.secondary)
                    TextField("In", value: $agent.priceInput, format: .number, prompt: Text(verbatim: "0"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                    Text("out").foregroundStyle(.secondary)
                        .padding(.leading, 6)
                    TextField("Out", value: $agent.priceOutput, format: .number, prompt: Text(verbatim: "0"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                }
                .fixedSize()
            }
            .help("Read and written; with both set, its spend shows in dollars")
            // Its own block: a paragraph reads from the left, under its label, not squeezed to the row's end.
            VStack(alignment: .leading, spacing: 6) {
                Text("Instructions")
                TextField("Instructions", text: $agent.role, prompt: Text("Who it is and how it works"), axis: .vertical)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...8)
            }
            if let program = ProviderKind(rawValue: agent.provider)?.subscription, !agent.isCoordinator {
                Text(agent.tools == .none
                     ? "Answers from what it is told, through \(program.name)."
                     : "When the coordinator asks it, \(program.name) answers, reading the project itself; it changes nothing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let provider = ProviderKind(rawValue: agent.provider), provider.needsKey, provider.keychain.isSavedForView == false {
                Text("Add an API key for \(provider.title) in Settings → Providers.")
                    .font(.caption)
                    .foregroundStyle(StudioColor.waiting)
            }
        } header: {
            HStack(spacing: 8) {
                AgentAvatar(agentID: agent.handle, size: 18)
                Text(verbatim: "@" + (agent.handle.isEmpty ? "…" : agent.handle))
                    .font(.body.monospaced().weight(.semibold))
                if agent.isCoordinator {
                    Label("Coordinator", systemImage: "star.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(StudioColor.accent)
                } else {
                    Button("Make Coordinator", action: makeCoordinator)
                        .buttonStyle(.link)
                        .font(.caption)
                }
                Spacer()
                Button(action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this agent")
                    .accessibilityLabel("Remove this agent")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in settingsChanged += 1 }
    }

    /// The model it asks when the field is empty: its provider's in Settings, or Settings' own provider's.
    private var modelPrompt: String {
        _ = settingsChanged
        _ = commonProviderID
        if let provider = ProviderKind(rawValue: agent.provider) { return ProviderSettings.model(for: provider) }
        return ProviderSettings.model(for: ProviderSettings.provider)
    }
}

extension ProjectAgent {
    /// Whether it asks a provider, model or effort of its own rather than Settings'.
    var hasOwnModel: Bool { !provider.isEmpty || !model.isEmpty || effort != nil }
}
