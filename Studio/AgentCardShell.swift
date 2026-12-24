import AgentClients
import StudioArt
import SwiftUI

/// The measures every row of the coding agents' cards reads, so the rows line up across sections and engines.
enum AgentRowMetrics {
    /// The icon column; captions are indented by it so they sit under the title.
    static let iconWidth: CGFloat = 24
    static let spacing: CGFloat = 10
    static let labelWidth: CGFloat = 132
    static let controlWidth: CGFloat = 140
    static let actionsWidth: CGFloat = 250
    static var inset: CGFloat { iconWidth + spacing }
}

/// What a place (sandbox, this Mac) says about an agent's login, in the same words and icon everywhere.
enum AgentPlaceStatus: Equatable {
    case signedIn, signedOut, checking, notChecked
    case failed(String)
    case note(String)

    var title: String {
        switch self {
        case .signedIn: String(localized: "Signed in")
        case .signedOut: String(localized: "Not signed in")
        case .checking: String(localized: "Checking…")
        case .notChecked: String(localized: "Not checked")
        case .failed: String(localized: "Check failed")
        case .note(let text): text
        }
    }
}

struct AgentStatusView: View {
    let status: AgentPlaceStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            switch status {
            case .signedIn: Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
            case .signedOut: Image(systemName: "exclamationmark.circle").foregroundStyle(StudioColor.waiting)
            case .checking: ProgressView().controlSize(.small)
            case .notChecked: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
            case .note: Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
            Text(verbatim: status.title)
                .foregroundStyle(status == .signedOut || status == .signedIn ? .primary : .secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .help(Text(verbatim: { if case .failed(let reason) = status { reason } else { "" } }()))
    }
}

/// One place an agent works: icon and title, a status in one slot, actions in one fixed trailing slot, a caption below.
struct AgentPlaceRow<Status: View, Actions: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    var caption: LocalizedStringKey?
    @ViewBuilder var status: Status
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: AgentRowMetrics.spacing) {
                Image(systemName: symbol).foregroundStyle(StudioColor.accent).frame(width: AgentRowMetrics.iconWidth)
                Text(title).font(.callout.weight(.semibold)).lineLimit(1).frame(width: AgentRowMetrics.labelWidth, alignment: .leading)
                status.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) { actions }
                    .font(.caption)
                    .controlSize(.small)
                    .frame(width: AgentRowMetrics.actionsWidth, alignment: .trailing)
            }
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, AgentRowMetrics.inset)
            }
        }
    }
}

/// An API key typed in the same way everywhere, with where it will be kept said under it.
struct AgentKeyField: View {
    let prompt: LocalizedStringKey
    let destination: LocalizedStringKey
    @Binding var key: String
    var disabled = false
    let save: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                SecureField(text: $key, prompt: Text(prompt)) { Text(prompt) }
                    .labelsHidden()
                    .onSubmit(save)
                Button("Save", action: save).disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || disabled)
                Button("Cancel", action: cancel)
            }
            Text(destination).font(.caption).foregroundStyle(.secondary)
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.leading, AgentRowMetrics.inset)
    }
}

/// The failure line under a section: the same colour and size everywhere.
struct AgentFailureLine: View {
    let text: String?
    var body: some View {
        if let text {
            Text(verbatim: text).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled).lineLimit(4)
                .padding(.leading, AgentRowMetrics.inset)
        }
    }
}

/// The card every coding agent has: avatar, name, a one-line summary, trailing controls, and sections that fold away.
struct AgentCardShell<Trailing: View, Content: View>: View {
    let agentID: String
    let title: String
    let subtitle: String
    var summary: AgentSummary = .none
    @Binding var expanded: Bool
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AgentAvatar(agentID: agentID, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title).font(.headline)
                    Text(verbatim: subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                summaryView
                trailing.controlSize(.small)
                Button { withAnimation(.snappy(duration: 0.18)) { expanded.toggle() } } label: {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 14)
                }
                .buttonStyle(.borderless)
                .help(expanded ? "Fold away" : "Show settings")
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.snappy(duration: 0.18)) { expanded.toggle() } }
            if expanded {
                VStack(alignment: .leading, spacing: 10) { content }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder private var summaryView: some View {
        switch summary {
        case .none: EmptyView()
        case .text(let text, let works):
            Label {
                Text(verbatim: text).lineLimit(1)
            } icon: {
                Image(systemName: works ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(works ? StudioColor.success : StudioColor.waiting)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

enum AgentSummary: Equatable {
    case none
    case text(String, works: Bool)
}

/// A section of a card: a divider, then its rows, spaced the same way everywhere.
struct AgentSection<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        Divider()
        VStack(alignment: .leading, spacing: 8) { content }
    }
}

/// The two Tokens settings every coding agent has, the same pickers in the same column.
struct AgentTokensSection: View {
    let agentID: String
    /// Whether the engine tells its tokens exactly; otherwise they are counted by estimate.
    let exact: Bool
    /// Whether a long conversation can be moved to a new session for this engine.
    let canStartFresh: Bool
    @AppStorage private var freshSession: Int
    @AppStorage private var turnBudget: Int

    init(agentID: String, exact: Bool, canStartFresh: Bool) {
        self.agentID = agentID
        self.exact = exact
        self.canStartFresh = canStartFresh
        ProviderSettings.migrateTokenSettings()
        _freshSession = AppStorage(wrappedValue: ProviderSettings.defaultFreshSession, ProviderSettings.freshSessionKey(for: agentID))
        _turnBudget = AppStorage(wrappedValue: ProviderSettings.defaultTurnBudget, ProviderSettings.turnBudgetKey(for: agentID))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: AgentRowMetrics.spacing) {
                Image(systemName: "gauge.with.dots.needle.33percent").foregroundStyle(StudioColor.accent).frame(width: AgentRowMetrics.iconWidth)
                Text("Tokens").font(.callout.weight(.semibold))
            }
            settingRow("Start a new session after") {
                Picker("Start a new session after", selection: $freshSession) {
                    Text("Off").tag(0)
                    Text(verbatim: "80K").tag(80_000)
                    Text(verbatim: "120K").tag(120_000)
                    Text(verbatim: "200K").tag(200_000)
                    if ![0, 80_000, 120_000, 200_000].contains(freshSession) {
                        Text("Custom (\(freshSession.formatted()))").tag(freshSession)
                    }
                }
                .disabled(!canStartFresh)
            }
            settingRow("Stop a turn at") {
                Picker("Stop a turn at", selection: $turnBudget) {
                    Text("Off").tag(0)
                    Text(verbatim: "3M").tag(3_000_000)
                    Text(verbatim: "5M").tag(5_000_000)
                    Text(verbatim: "10M").tag(10_000_000)
                    Text(verbatim: "20M").tag(20_000_000)
                    if ![0, 3_000_000, 5_000_000, 10_000_000, 20_000_000].contains(turnBudget) {
                        Text("Custom (\(turnBudget.formatted()))").tag(turnBudget)
                    }
                }
            }
            Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.leading, AgentRowMetrics.inset)
        }
    }

    private var caption: LocalizedStringKey {
        switch (exact, canStartFresh) {
        case (true, true): "A long conversation goes on in a new session, and a turn stops at its limit; “go on” continues it in the same session."
        case (true, false): "A turn stops at its limit; “go on” continues it in the same session. A new session after a long conversation is only for Claude Code so far."
        case (false, true): "Counted by estimate. A long conversation goes on in a new session, and a turn stops at its limit."
        case (false, false): "Counted by estimate. A turn stops at its limit; “go on” continues it. A new session after a long conversation is only for Claude Code so far."
        }
    }

    private func settingRow<Control: View>(_ title: LocalizedStringKey, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: AgentRowMetrics.spacing) {
            Color.clear.frame(width: AgentRowMetrics.iconWidth, height: 1)
            Text(title).font(.caption).frame(width: AgentRowMetrics.labelWidth * 1.5, alignment: .leading)
            Spacer(minLength: 0)
            control().labelsHidden().controlSize(.small).frame(width: AgentRowMetrics.controlWidth)
        }
        .font(.caption)
    }
}
