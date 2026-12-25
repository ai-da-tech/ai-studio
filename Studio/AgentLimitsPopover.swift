import AgentClients
import Environments
import Foundation
import StudioArt
import SwiftUI

/// Account usage is held in memory. Reopening the Claude card reuses the last check.
@MainActor @Observable
final class AgentLimitsModel {
    enum Phase { case idle, loading, loaded(AgentAccountLimits), failed(String) }

    let agent: CLIAgent
    private(set) var phase = Phase.idle
    private(set) var resetting = false
    var confirmsReset = false
    private var provider: (any AgentLimitsProviding)?
    private var codex: CodexAppServerSession?
    private static let cache = AgentAccountLimitsCache()
    static let claude = AgentLimitsModel(agent: .claude)
    private(set) var lastCheck: Date?

    init(agent: CLIAgent) { self.agent = agent }

    var limits: AgentAccountLimits? { if case .loaded(let limits) = phase { limits } else { nil } }
    var isLoading: Bool { if case .loading = phase { true } else { false } }
    /// The reset is offered only where the engine has one and a credit is left.
    var canReset: Bool { (provider?.canReset ?? false) && (limits?.resetsAvailable ?? 0) > 0 }

    func read(refresh: Bool = false) async {
        guard !isLoading else { return }
        phase = .loading
        defer { lastCheck = .now }
        do {
            let agent = agent
            let found = try await Self.cache.limits(for: agent, refresh: refresh) { [self] in
                try await makeProvider().readLimits()
            }
            phase = .loaded(found)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Uses one reset, after the user confirmed it, and reads again.
    func reset() async {
        guard let provider, provider.canReset, !resetting else { return }
        resetting = true
        defer { resetting = false }
        do {
            try await provider.resetLimits()
            phase = .idle
            await read(refresh: true)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func close() {
        let session = codex
        codex = nil
        provider = nil
        if let session { Task { await session.close() } }
    }

    private func makeProvider() async throws -> any AgentLimitsProviding {
        if let provider { return provider }
        let made: any AgentLimitsProviding
        if agent == .codex {
            let session = try await ExternalAgents.shared.startCodex(on: LocalHost(), in: NSHomeDirectory()) { _ in nil }
            codex = session
            made = session
        } else if let found = agent.limitsProvider(on: LocalHost()) {
            made = found
        } else {
            throw HostFailure(String(localized: "\(agent.name) has no way to read its limits."))
        }
        provider = made
        return made
    }
}

/// The header's Balance button: opens the popover and starts the read.
struct AgentBalanceButton: View {
    let model: AgentLimitsModel
    @Binding var shown: Bool

    var body: some View {
        Button { shown.toggle() } label: {
            Label("Balance", systemImage: "gauge.with.needle")
        }
        .help("Plan, usage windows and when they reset")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            AgentLimitsPopover(model: model)
        }
    }
}

struct AgentLimitsPopover: View {
    @Bindable var model: AgentLimitsModel
    var inline = false
    @AppStorage("claude.balanceRefreshMinutes") private var refresh = BalanceRefresh.manual
    @Environment(\.scenePhase) private var scenePhase

    private struct Schedule: Equatable {
        let interval: BalanceRefresh
        let lastCheck: Date?
    }

    private var schedule: Schedule {
        let enabled = inline && scenePhase == .active && !UserDefaults.standard.bool(forKey: "StudioDemo")
        return Schedule(interval: enabled ? refresh : .manual, lastCheck: model.lastCheck)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if inline {
                    Text("Subscription limits on this Mac").font(.headline)
                } else {
                    Text("\(model.agent.name) balance").font(.headline)
                }
                Spacer()
                if model.isLoading || model.resetting { ProgressView().controlSize(.small) }
            }
            if inline {
                Picker("Balance refresh", selection: $refresh) {
                    Text("Manual only").tag(BalanceRefresh.manual)
                    Text("Every 15 minutes").tag(BalanceRefresh.quarterHour)
                    Text("Every 30 minutes").tag(BalanceRefresh.halfHour)
                    Text("Every hour").tag(BalanceRefresh.hourly)
                }.fixedSize()
                if refresh != .manual {
                    Text("Automatic checks run only while this card is open and the window is active.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            content
            Divider()
            footer
        }
        .font(.callout)
        .padding(inline ? 0 : 14)
        .frame(width: inline ? nil : 340)
        .task {
            if !inline, case .idle = model.phase { await model.read() }
        }
        .task(id: schedule) { [schedule] in
            guard let delay = schedule.interval.delay(after: schedule.lastCheck) else { return }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, schedule == self.schedule, !model.isLoading,
                  model.limits?.state != .signInAgain else { return }
            // Let an already requested read finish even if the user switches tabs.
            Task { await model.read(refresh: true) }
        }
        .onDisappear { model.close() }
        .confirmationDialog("Use 1 of \(model.limits?.resetsAvailable ?? 0) resets?", isPresented: $model.confirmsReset) {
            Button("Use Reset", role: .destructive) { Task { await model.reset() } }
        } message: {
            Text("This resets the usage windows now. A used reset can’t be given back.")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle:
            Text("Not read yet").foregroundStyle(.secondary)
        case .loading:
            Text("Reading…").foregroundStyle(.secondary)
        case .failed(let message):
            Label { Text(verbatim: message).textSelection(.enabled).lineLimit(6) } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
            }
            .font(.caption)
        case .loaded(let limits):
            loaded(limits)
        }
    }

    @ViewBuilder private func loaded(_ limits: AgentAccountLimits) -> some View {
        switch limits.state {
        case .signInAgain:
            Label("Sign in again", systemImage: "exclamationmark.circle").foregroundStyle(StudioColor.waiting)
        case .notAvailable(let reason):
            Text(verbatim: reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .available:
            EmptyView()
        }
        if let plan = limits.plan {
            LabeledContent("Plan") { Text(verbatim: plan) }
        }
        ForEach(limits.windows) { window in
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(verbatim: window.label)
                    Spacer()
                    if let used = window.usedPercent { Text("\(Int(used.rounded()))% used").foregroundStyle(.secondary) }
                }
                if let used = window.usedPercent { ProgressView(value: min(max(used, 0), 100), total: 100).tint(Self.tint(used)) }
                if let resets = window.resetsAt {
                    Text(Self.resetText(resets)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if let credits = limits.credits { Text(verbatim: credits).foregroundStyle(.secondary) }
        if let resets = limits.resetsAvailable { LabeledContent("Resets available") { Text("\(resets)") } }
        if limits.state == .available, limits.windows.isEmpty, limits.credits == nil, limits.plan == nil, let raw = limits.rawText {
            Text(verbatim: raw).font(.caption.monospaced()).textSelection(.enabled).lineLimit(12)
        } else if let raw = limits.rawText, limits.windows.isEmpty, limits.plan == nil {
            Text(verbatim: raw).font(.caption.monospaced()).textSelection(.enabled).lineLimit(12)
        }
        if limits.state == .available {
            Text("Updated \(limits.fetchedAt, style: .relative) ago · from this Mac’s login").font(.caption).foregroundStyle(.tertiary)
        }
    }

    private var footer: some View {
        HStack {
            Button(inline ? String(localized: "Check balance") : String(localized: "Retry")) {
                Task { await model.read(refresh: true) }
            }.disabled(model.isLoading || model.resetting)
            if let url = model.limits?.dashboard ?? Self.fallbackDashboard(model.agent) {
                Link("Open dashboard", destination: url)
            }
            Spacer()
            if model.canReset {
                Button("Reset…", role: .destructive) { model.confirmsReset = true }.disabled(model.resetting)
            }
        }
        .controlSize(.small)
    }

    private static func fallbackDashboard(_ agent: CLIAgent) -> URL? {
        switch agent {
        case .claude: URL(string: "https://claude.ai/settings/usage")
        case .codex: URL(string: "https://chatgpt.com/codex/settings/usage")
        case .cursor: URL(string: "https://cursor.com/dashboard?tab=usage")
        case .opencode: URL(string: "https://opencode.ai/zen")
        case .kiro: URL(string: "https://app.kiro.dev/account/usage")
        }
    }

    private static func tint(_ used: Double) -> Color {
        used >= 90 ? StudioColor.failure : used >= 70 ? StudioColor.waiting : StudioColor.accent
    }

    /// "Resets in 2h 10m (14:30)".
    static func resetText(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(date.timeIntervalSince(now))
        let clock = date.formatted(date: seconds > 86_400 ? .abbreviated : .omitted, time: .shortened)
        guard seconds > 0 else { return String(localized: "Reset at \(clock)") }
        let days = seconds / 86_400, hours = seconds % 86_400 / 3_600, minutes = seconds % 3_600 / 60
        let left = days > 0 ? "\(days)d \(hours)h" : hours > 0 ? "\(hours)h \(minutes)m" : "\(max(minutes, 1))m"
        return String(localized: "Resets in \(left) (\(clock))")
    }
}
