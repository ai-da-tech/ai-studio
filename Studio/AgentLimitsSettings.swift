import AgentKit
import Foundation
import Orchestration
import Observation
import SwiftUI

extension AgentLimits {
    static let key = "AgentLimits"

    /// Tokens as a short count: 32K.
    static func short(_ tokens: Int) -> String { tokens % 1_000 == 0 ? "\(tokens / 1_000)K" : tokens.formatted() }

    /// The limits as Settings keeps them; read where a run starts, on any thread.
    static var saved: AgentLimits {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(AgentLimits.self, from: $0) } ?? AgentLimits()
    }
}

/// Settings' limits for every agent and each agent's own, as the pages that change them see them.
@MainActor @Observable
final class AgentLimitsStore {
    static let shared = AgentLimitsStore()

    private(set) var limits = AgentLimits.saved

    private init() {
        // Steps a made agent was given before they were set here stay its own; 30 was what every one started with.
        let adopted = "AgentLimits.adoptedCustomSteps"
        guard !UserDefaults.standard.bool(forKey: adopted) else { return }
        UserDefaults.standard.set(true, forKey: adopted)
        let own = CustomAgents.shared.agents.filter { $0.maxSteps != 30 && limits.ownSteps[$0.id] == nil }
        if !own.isEmpty { change { limits in for agent in own { limits.ownSteps[agent.id] = agent.maxSteps } } }
    }

    func change(_ edit: (inout AgentLimits) -> Void) {
        edit(&limits)
        UserDefaults.standard.set(try? JSONEncoder().encode(limits), forKey: AgentLimits.key)
    }

    /// A Settings value for every agent.
    var steps: Binding<Int> { Binding(get: { self.limits.steps }, set: { value in self.change { $0.steps = value } }) }
    var tokens: Binding<Int> { Binding(get: { self.limits.tokens }, set: { value in self.change { $0.tokens = value } }) }

    /// An agent's own value; nil follows Settings.
    func ownSteps(_ agent: String) -> Binding<Int?> {
        Binding(get: { self.limits.ownSteps[agent] }, set: { value in self.change { $0.ownSteps[agent] = value } })
    }

    func ownTokens(_ agent: String) -> Binding<Int?> {
        Binding(get: { self.limits.ownTokens[agent] }, set: { value in self.change { $0.ownTokens[agent] = value } })
    }
}

/// The rows that set Settings' limits for every agent.
struct AgentLimitRows: View {
    @Bindable private var store = AgentLimitsStore.shared
    @AppStorage(AgentProfile.budgetKey) private var compactAt = AgentProfile.standardBudget
    @AppStorage(Retry.attemptsKey) private var retries = Retry.defaultAttempts
    @AppStorage(SubagentTool.limitKey) private var subagents = SubagentTool.defaultLimit

    var body: some View {
        LabeledContent("Steps per run") {
            HStack(spacing: 6) {
                Text(verbatim: "\(store.limits.steps)").monospacedDigit()
                Stepper("Steps per run", value: store.steps, in: AgentLimits.stepRange, step: 5).labelsHidden()
            }
        }
        Picker("Tokens per answer", selection: store.tokens) {
            ForEach(AgentLimits.tokenChoices, id: \.self) { Text(verbatim: AgentLimits.short($0)).tag($0) }
        }
        Picker("Sum the conversation up at", selection: $compactAt) {
            Text(verbatim: "100K").tag(100_000)
            Text(verbatim: "150K").tag(150_000)
            Text(verbatim: "200K").tag(200_000)
            Text(verbatim: "300K").tag(300_000)
            Text("The model’s whole window").tag(0)
        }
        .help("Every step of an agent reads its whole conversation again: summed up sooner, a long task costs far fewer tokens, and the agent keeps less of the detail. With the whole window, Claude Code sums up at its own size, about 400K. A context chosen for a provider wins.")
        Picker("Subagents at once", selection: $subagents) {
            ForEach(Array(SubagentTool.limitRange), id: \.self) { Text(verbatim: "\($0)").tag($0) }
        }
        .help("How many subagents an agent AI Studio runs may give jobs to at the same time. Claude Code and Codex run theirs as they decide.")
        Picker("Ask again when a provider is busy", selection: $retries) {
            ForEach(Retry.attemptChoices, id: \.self) { count in
                if count == 0 { Text("Never").tag(count) } else { Text("\(count) times").tag(count) }
            }
        }
        .help("A request the provider refused as overloaded or rate-limited, or that lost its connection, is asked again after a wait that grows each time, up to a minute, before the run stops with the error.")
    }
}

/// An agent's own limits on its page: "Default" until chosen.
struct AgentOwnLimitRows: View {
    let agentID: String
    @Bindable private var store = AgentLimitsStore.shared

    var body: some View {
        let steps = store.ownSteps(agentID)
        LabeledContent("Steps") {
            HStack(spacing: 6) {
                if steps.wrappedValue != nil {
                    Button("Reset") { steps.wrappedValue = nil }
                        .buttonStyle(.link)
                        .help("Follow Settings again")
                }
                Text(steps.wrappedValue.map { "\($0)" } ?? String(localized: "Default (\(store.limits.steps))"))
                    .monospacedDigit()
                    .foregroundStyle(steps.wrappedValue == nil ? .secondary : .primary)
                Stepper("Steps", value: Binding(get: { steps.wrappedValue ?? store.limits.steps }, set: { steps.wrappedValue = $0 }),
                        in: AgentLimits.stepRange, step: 5)
                    .labelsHidden()
            }
        }
        Picker("Tokens", selection: store.ownTokens(agentID)) {
            Text("Default (\(AgentLimits.short(store.limits.tokens)))").tag(Int?.none)
            ForEach(AgentLimits.tokenChoices, id: \.self) { Text(verbatim: AgentLimits.short($0)).tag(Int?.some($0)) }
        }
    }
}
