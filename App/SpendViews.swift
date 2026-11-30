import Store
import StudioArt
import SwiftUI

/// Tokens in short: 12.3K.
func shortTokens(_ count: Int) -> String {
    count.formatted(.number.notation(.compactName))
}

func money(_ amount: Double) -> String {
    amount.formatted(.currency(code: "USD").precision(.fractionLength(amount < 1 ? 3 : 2)))
}

/// What a task cost so far, by its header: tokens, and money where the agents have prices; who spent what in
/// the tooltip.
struct TaskSpendChip: View {
    let workspace: TaskWorkspace
    let task: ProjectTask

    var body: some View {
        let spend = workspace.spend(of: task.id)
        if !spend.isEmpty {
            let tokens = spend.reduce(0) { $0 + $1.tokens }
            let costs = spend.compactMap(workspace.cost)
            HStack(spacing: 4) {
                Image(systemName: "gauge.with.dots.needle.33percent")
                Text(verbatim: shortTokens(tokens))
                if !costs.isEmpty { Text(verbatim: "· " + money(costs.reduce(0, +))) }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .help(Text(verbatim: spend.map { line($0) }.joined(separator: "\n")))
        }
    }

    private func line(_ spend: AgentSpend) -> String {
        "@\(spend.agentID) · \(spend.model): \(shortTokens(spend.inputTokens)) in, \(shortTokens(spend.outputTokens)) out"
            + (workspace.cost(spend).map { " · " + money($0) } ?? "")
    }
}

/// The project's spend this month on its panel: each agent's tokens and, where priced, money.
struct ProjectSpendCard: View {
    let workspace: TaskWorkspace

    var body: some View {
        let spend = workspace.monthSpend()
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Spend this month").font(.headline)
                Spacer()
                let costs = spend.compactMap(workspace.cost)
                if !costs.isEmpty {
                    Text(verbatim: money(costs.reduce(0, +))).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if spend.isEmpty {
                Text("Nothing yet. Agents’ tokens show up here as they work.")
                    .foregroundStyle(.secondary)
            }
            ForEach(spend) { item in
                HStack(spacing: 8) {
                    AgentAvatar(agentID: item.agentID, size: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "@" + item.agentID).font(.callout.weight(.medium))
                        Text(verbatim: item.model).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(verbatim: shortTokens(item.tokens)).font(.callout.monospacedDigit())
                        if let cost = workspace.cost(item) {
                            Text(verbatim: money(cost)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}
