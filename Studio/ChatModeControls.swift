import AgentClients
import ImageIO
import AgentKit
import Orchestration
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// The conversation's mode, as in Claude Code — Manual, Accept edits, Plan, Auto — with the agent's effort under it.
/// ⇧Tab in the message field goes to the next mode; the menu can make the mode the role's.
struct ModeMenu: View {
    let session: AgentSession
    @State private var isOpen = false

    var body: some View {
        let mode = session.mode
        Button { isOpen.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Image(systemName: mode.symbol)
                    Text(mode.title).lineLimit(1).fixedSize()
                }
                Image(systemName: mode.symbol)
            }
            .font(.caption.weight(mode == .manual ? .regular : .semibold))
            .foregroundStyle(mode.tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .glassEffect(.regular.tint(mode == .manual ? nil : mode.tint.opacity(0.14)).interactive(), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(Text("\(Text(mode.title)): \(Text(mode.summary)). ⇧Tab switches the mode."))
        .accessibilityLabel(Text("Mode: \(Text(mode.title))"))
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            ModePanel(session: session)
        }
    }
}

extension AgentMode {
    var tint: Color {
        switch self {
        case .manual: .secondary
        case .acceptEdits: StudioColor.accent
        case .plan: StudioColor.success
        case .auto: StudioColor.waiting
        }
    }
}

/// Catches ⇧Tab in its window while `isActive`, ahead of AppKit's text field, which would move the focus with it.
struct ShiftTabCatcher: NSViewRepresentable {
    let isActive: Bool
    let action: @MainActor () -> Void

    final class Catcher: NSView {
        var isActive = false
        var action: @MainActor () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActive, event.window === self.window, event.keyCode == 48,
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .shift else { return event }
                MainActor.assumeIsolated { self.action() }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> Catcher { Catcher() }

    func updateNSView(_ view: Catcher, context: Context) {
        view.isActive = isActive
        view.action = action
    }
}

/// The mode menu's panel: the four modes, the effort as a slider, and the role's default.
struct ModePanel: View {
    let session: AgentSession

    var body: some View {
        // Read so the default's line follows a change made here.
        let _ = AgentModes.shared.mode(for: session.agent.id)
        let current = session.mode
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Mode").font(.headline)
                Spacer()
                Text("⇧Tab to switch").font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 2) {
                ForEach(AgentMode.allCases) { mode in
                    Button { session.mode = mode } label: {
                        HStack(spacing: 10) {
                            Image(systemName: mode.symbol)
                                .foregroundStyle(mode == .manual ? Color.primary : mode.tint)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(mode.title).fontWeight(.medium)
                                Text(mode.summary).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 12)
                            if mode == current { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(StudioColor.accent) }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(mode == current ? Color.secondary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if session.scope != .chats {
                if session.inheritedAuto && session.chosenMode == nil {
                    Label("Auto inherited from a parent task", systemImage: "arrow.turn.left.up")
                        .font(.caption).foregroundStyle(.secondary)
                } else if session.inheritedAuto {
                    Button("Use the parent task’s mode") { session.resumeInheritedAuto() }
                        .buttonStyle(.link).font(.caption)
                } else {
                    Text("Auto applies to this task and its subtasks unless a subtask has its own mode.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            let role = session.agent.id
            if current != session.defaultMode {
                Button("Make \(Text(current.title)) @\(role)’s Default") { session.makeModeDefault() }
                    .buttonStyle(.link)
                    .font(.caption)
            } else {
                Text("@\(role) starts in this mode").font(.caption).foregroundStyle(.secondary)
            }
            EffortSlider(session: session)
        }
        .padding(14)
        .frame(width: 350)
    }
}

/// How hard the agent thinks, as a slider over its levels: the provider's for AI Studio's agents and a team's, the
/// agent's own thinking levels for an external one. Its common setting until moved.
struct EffortSlider: View {
    let session: AgentSession
    @AppStorage private var effort: String
    @AppStorage private var providerID: String

    init(session: AgentSession) {
        self.session = session
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(session.agent.id))
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(session.agent.id))
    }

    private var member: ProjectAgent? { session.teamMember?(session.agent.id) }
    private var external: AgentConfigOption? { session.agentOptions.first { $0.category == "thought_level" } }

    /// The levels, their names, the one in use and whether it is the agent's own choice.
    private var scale: (values: [String], names: [String], current: String, own: Bool)? {
        if let external {
            return (external.choices.map(\.value), external.choices.map(\.name), external.currentValue, true)
        }
        let _ = (effort, providerID)
        let provider = session.policy(session.agent).provider
        guard !provider.efforts.isEmpty else { return nil }
        let policy = session.policy(session.agent)
        let own = policy.effort ?? ""
        let current = own.isEmpty ? ProviderSettings.effort(for: provider) ?? "" : own
        return (provider.efforts, provider.efforts.map { $0.capitalized }, current, policy.effortSource != .common)
    }

    /// Kept where the effort comes from now — this chat, the project, the agent — else as the agent's own.
    private func choose(_ level: String) {
        if let external { session.setAgentOption(external.id, to: level); return }
        let from = session.policy(session.agent).effortSource
        let at: EngineSource = from == .common ? (member != nil ? .project : .agent) : from
        var engine = session.engine(at: at)
        engine.effort = level
        session.saveEngine(engine, at: at)
    }

    var body: some View {
        if let scale {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Effort").font(.headline)
                    let name = scale.values.firstIndex(of: scale.current).map { scale.names[$0] }
                    Text(verbatim: name.map { "(\($0))" } ?? "").foregroundStyle(.secondary)
                    Spacer()
                    if scale.own, external == nil {
                        Button("Default") { choose("") }.buttonStyle(.link).font(.caption)
                    }
                }
                let index = Binding<Double>(
                    get: { Double(scale.values.firstIndex(of: scale.current) ?? scale.values.count / 2) },
                    set: { value in
                        let level = scale.values[min(max(Int(value.rounded()), 0), scale.values.count - 1)]
                        if level != scale.current { choose(level) }
                    })
                Slider(value: index, in: 0...Double(max(scale.values.count - 1, 1)), step: 1) {
                    Text("Effort")
                } minimumValueLabel: {
                    Text(verbatim: scale.names.first ?? "").font(.caption2).foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Text(verbatim: scale.names.last ?? "").font(.caption2).foregroundStyle(.secondary)
                }
                .labelsHidden()
                .disabled(session.isRunning || scale.values.count < 2)
                .help("How hard the agent's model thinks before it answers")
            }
        }
    }
}

/// What would keep the agent's engine from answering, said before the message is sent, with the way to fix it: no key
/// for its provider, its subscription's program not on this Mac, a model its provider doesn't list.
struct EngineCheckNote: View {
    let session: AgentSession
    @Environment(\.openWindow) private var openWindow
    private var programs: SubscriptionPrograms { .shared }
    private let models = ProviderModels.shared

    var body: some View {
        let provider = session.policy(session.agent).provider
        problem
            .task(id: provider) { if let needed { programs.check(needed) } }
    }

    /// The program a role on a subscription answers through in text: Claude Code reading questions on its input or
    /// Codex's app-server, kept for the conversation. Agents and roles with tools run on this Mac through the adapters
    /// AI Studio fetches itself, so they need nothing installed.
    private var needed: CLIAgent? {
        guard ExternalAgents.shared.cliAgent(for: session.agent) == nil, ExternalAgents.shared.agent(for: session.agent) == nil else { return nil }
        // Cursor, Kiro and OpenCode aren't fetched by AI Studio: a role on one needs the program itself.
        if let program = session.engineProgram { return program.acpCommand(freely: false) != nil ? program : nil }
        return session.policy(session.agent).provider.subscription?.agent
    }

    @ViewBuilder private var problem: some View {
        let policy = session.policy(session.agent)
        let provider = policy.provider
        // The agent's program — the agent itself, or its subscription's — not on this Mac: one button installs it.
        if session.runsOnThisMac, let needed, programs.installed[needed] == false {
            AgentProgramInstall(agent: needed, programs: programs)
        } else if ExternalAgents.shared.cliAgent(for: session.agent) != nil || ExternalAgents.shared.agent(for: session.agent) != nil {
            // External agents bring their own engine.
            EmptyView()
        } else if !provider.isReady {
            Button { SidebarItem.show(.providers, with: openWindow) } label: {
                Label("No key for \(provider.title) — Providers…", systemImage: "key")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioColor.failure)
            }
            .buttonStyle(.plain)
            .help("Agents on this provider can’t answer until its key is added in Agents → Providers")
        } else if isUnknown(policy.model, on: provider) {
            Button {
                // The model goes back to the provider's own from Settings, where it was chosen.
                var engine = session.engine(at: policy.source)
                engine.model = ""
                session.saveEngine(engine, at: policy.source)
            } label: {
                Label("\(policy.model) isn’t on \(provider.title)’s list — Use \(ProviderSettings.model(for: provider))", systemImage: "questionmark.diamond")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioColor.waiting)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("The provider may refuse a model it doesn’t list; click to use its model from Settings")
        }
    }

    /// A model the provider's list, once read, doesn't have; the subscriptions' own default and models on this Mac
    /// aren't judged.
    private func isUnknown(_ model: String, on provider: ProviderKind) -> Bool {
        guard source(provider), model != SubscriptionBackend.defaultModel, !model.isEmpty else { return false }
        let list = models.models(of: provider)
        return !list.isEmpty && !list.contains { $0.id == model || $0.id == model.replacingOccurrences(of: "[1m]", with: "") }
    }

    private func source(_ provider: ProviderKind) -> Bool { !provider.isOnThisMac }
}
