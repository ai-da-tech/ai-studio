import AgentClients
import ImageIO
import AgentKit
import Orchestration
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// A question, then the agent's steps and answer.
struct TurnView: View, Equatable {
    let turn: AgentSession.Turn
    /// The conversation's last turn, with nothing running: a paused run can be continued from it.
    var isLast = false
    var carryOn: () -> Void = {}

    /// A finished turn stays as drawn while the one under way streams: its closure is new on every redraw and
    /// would otherwise have each turn of the conversation drawn again for every word of the answer.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.turn.id == rhs.turn.id && lhs.isLast == rhs.isLast && lhs.turn.transcript == rhs.turn.transcript
                && lhs.turn.estimated == rhs.turn.estimated
                && lhs.turn.errorMessage == rhs.turn.errorMessage && lhs.turn.usage == rhs.turn.usage && lhs.turn.engine == rhs.turn.engine
                && lhs.turn.files == rhs.turn.files && lhs.turn.added == rhs.turn.added && lhs.turn.unprompted == rhs.turn.unprompted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !turn.files.isEmpty {
                HStack(spacing: 8) {
                    ForEach(turn.files, id: \.self) { file in
                        Button { NSWorkspace.shared.open(file) } label: {
                            VStack(spacing: 4) {
                                FileThumbnail(file: file, side: 64)
                                Text(verbatim: file.lastPathComponent).font(.caption2).lineLimit(1).truncationMode(.middle).frame(maxWidth: 80)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(file.lastPathComponent)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 80)
            }
            if !turn.question.isEmpty {
                Text(verbatim: turn.question)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 80)
            }
            if turn.unprompted {
                Label("Went on by itself: work it left running came back", systemImage: "arrow.uturn.backward.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .top, spacing: 10) {
            AgentAvatar(agentID: turn.agentID, size: 24)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(verbatim: "@\(turn.agentID)")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AgentLook.color(turn.agentID))
                    if !turn.transcript.isFinished && turn.errorMessage == nil {
                        HaloMark(isThinking: true)
                            .frame(width: 14, height: 14)
                    }
                    TurnEngineLabel(engine: turn.engine, usage: turn.usage, estimated: turn.estimated)
                }
                if turn.transcript.isCompacted {
                    Label("The earlier conversation was summed up to keep within the model’s context.", systemImage: "rectangle.compress.vertical")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                RunView(transcript: turn.transcript)
                    .modifier(StreamingHeight(active: !turn.transcript.isFinished && turn.errorMessage == nil))
                if let steps = turn.transcript.pausedAfter {
                    HStack(spacing: 10) {
                        Label("Paused after \(steps) steps; the work so far is kept.", systemImage: "pause.circle")
                            .font(.callout)
                            .foregroundStyle(StudioColor.waiting)
                        if isLast {
                            Button("Continue", action: carryOn)
                                .controlSize(.small)
                        }
                    }
                }
                if turn.transcript.isRefused {
                    Text("The model declined to continue.")
                        .foregroundStyle(StudioColor.waiting)
                }
                if let error = turn.errorMessage {
                    Text(verbatim: error)
                        .font(.callout)
                        .foregroundStyle(StudioColor.failure)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            }
            // What the user wrote while it worked: here at the end, where the reader is, from the moment it was sent.
            ForEach(turn.added) { message in
                SentWhileWorking(text: message.shown, caption: message.state == .taken
                                 ? String(localized: "Added while it worked")
                                 : String(localized: "Sent: the agent reads it at its next step"),
                                 symbol: message.state == .taken ? "text.badge.plus" : "paperplane")
            }
        }
    }
}

/// A message the user wrote while the agent worked, in the conversation as the user's own, with where it stands.
struct SentWhileWorking: View {
    let text: String
    let caption: String
    let symbol: String
    /// Takes a message that is still waiting back; nil where it can't be.
    var withdraw: (() -> Void)?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 6) {
                Label(caption, systemImage: symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let withdraw {
                    Button(action: withdraw) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless)
                        .help("Don't send it")
                        .accessibilityLabel("Don't send it")
                }
            }
            Text(verbatim: text)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 80)
    }
}

/// What the chat shows before the first question.
struct EmptyChat: View {
    let agents: [AgentProfile]

    var body: some View {
        VStack(spacing: 14) {
            HaloMark()
                .frame(width: 44, height: 44)
            Text("Ask the project’s agents")
                .font(.title3.weight(.semibold))
            Text("Type below or press Fn and speak. Agents work in the project and ask before they change anything.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
            HStack(spacing: 6) {
                ForEach(agents) { agent in
                    Text(verbatim: "@\(agent.id)")
                        .font(.caption)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }
}

/// The agent asks to run a tool: what it wants to do, and the user's three answers.
struct ApprovalCard: View {
    let approval: AgentSession.Approval
    let isTask: Bool
    let resolve: (AgentSession.Choice) -> Void

    var body: some View {
        if let plan = approval.call.arguments["plan"]?.stringValue { planCard(plan) } else { toolCard }
    }

    /// The agent leaves Plan with its plan: approving it lets it go on in Accept edits, or in Auto.
    private func planCard(_ plan: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: AgentMode.plan.symbol)
                    .foregroundStyle(AgentMode.plan.tint)
                Text("Approve @\(approval.requester)’s plan?")
                    .font(.callout.weight(.semibold))
            }
            ScrollView {
                Text((try? AttributedString(markdown: plan, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(plan))
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 280)
            if isTask { scopeNote }
            HStack(spacing: 8) {
                Button("Approve") { resolve(.once) }
                    .buttonStyle(.glassProminent)
                    .help("The agent carries the plan out, editing files without asking; commands still ask")
                Button("Approve and Switch to Auto") { resolve(.everything) }
                    .help("The agent carries the plan out and asks only before harmful commands")
                Spacer()
                Button("Keep Planning", role: .cancel) { resolve(.deny) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(AgentMode.plan.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(AgentMode.plan.tint.opacity(0.35)))
    }

    private var toolCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .foregroundStyle(StudioColor.waiting)
                Text("Run \(Text(verbatim: approval.spec.name).foregroundStyle(StudioColor.identifier))?")
                    .font(.callout.weight(.semibold))
            }
            Text(verbatim: "@" + approval.requester).font(.caption.weight(.medium))
            if approval.spec.name.hasPrefix("docker_"), let socket = approval.spec.description.components(separatedBy: "Docker socket: ").dropFirst().last {
                Text(verbatim: "Docker · " + socket).font(.caption.monospaced()).textSelection(.enabled)
            }
            let summary = approval.summary
            if !summary.isEmpty {
                let content = Text(verbatim: summary)
                    .font(.code(-2))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                ViewThatFits(in: .vertical) {
                    content.fixedSize(horizontal: false, vertical: true)
                    ScrollView { content }
                }
                .frame(maxHeight: 100)
            }
            if approval.requiresExplicitChoice {
                Text("This action requires separate approval.").font(.caption)
            }
            if isTask && !approval.requiresExplicitChoice && !approval.spec.name.hasPrefix("ask_agent.@") { scopeNote }
            HStack(spacing: 8) {
                Button("Allow once") { resolve(.once) }
                    .buttonStyle(.glassProminent)
                if approval.spec.canBeGranted && !approval.requiresExplicitChoice {
                    Button("Allow for @\(approval.requester)") { resolve(.forAgent) }
                }
                if !approval.requiresExplicitChoice && !approval.spec.name.hasPrefix("ask_agent.@") {
                    Button("Allow and Switch to Auto") { resolve(.everything) }
                        .help("Runs this, and from now on edits and ordinary commands here without asking; harmful commands still ask. The mode is under the message field (⇧Tab).")
                }
                Spacer()
                Button("Deny", role: .cancel) { resolve(.deny) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(StudioColor.waiting.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.waiting.opacity(0.35)))
    }

    private var scopeNote: some View {
        Text("Auto applies to this task and its subtasks unless a subtask has its own mode.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

extension AgentSession.Approval {
    /// The call's arguments as the user should see them: a command or path alone, otherwise the JSON.
    var summary: String {
        let arguments = call.arguments
        for key in ["plan", "command", "target", "path", "text"] {
            if let value = arguments[key]?.stringValue { return value }
        }
        if case .object(let fields) = arguments, fields.isEmpty { return "" }
        return String(decoding: arguments.json(), as: UTF8.self)
    }
}

/// Who answers in the composer: the agent's avatar and handle, and the model it runs on.
struct ComposerAgentLabel: View {
    let agentID: String
    let model: String
    let canChange: Bool
    /// Where the model is set: a mark for this chat's or the project's own choice.
    var source = EngineSource.common

    var body: some View {
        HStack(spacing: 6) {
            AgentAvatar(agentID: agentID, size: 18)
            // One name for an agent everywhere — the Agents page's: the default one was "AI Studio" here and "@default"
            // in the transcript (the check of 2026-12-14).
            Text(verbatim: "@\(agentID)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            if source == .chat || source == .project {
                Image(systemName: source == .chat ? "pin.fill" : "folder.fill")
                    .font(.caption2)
                    .foregroundStyle(StudioColor.accent)
                    .accessibilityLabel(source == .chat ? Text("Set for this chat") : Text("Set for this project"))
            }
            if !model.isEmpty {
                Text(verbatim: model)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if canChange {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 3)
        .padding(.trailing, 9)
        .padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
    }
}

extension EnvironmentValues {
    @Entry var followsChatEnd = true
}

/// Measure the natural height independently of the animated frame. A new measurement retargets
/// the current animation, even if a command finishes before the previous lines have settled.
private struct StreamingHeight: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.followsChatEnd) private var followsEnd
    @State private var height: CGFloat?

    func body(content: Content) -> some View {
        let animateHeight = active && followsEnd && !reduceMotion
        content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize?.self) { geometry in
                animateHeight ? geometry.size : nil
            } action: { old, new in
                guard let new else {
                    if height != nil { height = nil }
                    return
                }
                guard height != new.height else { return }
                let animate = height != nil && old?.width == new.width
                withAnimation(animate ? .smooth(duration: 0.18) : nil) {
                    height = new.height
                }
            }
            .frame(height: animateHeight ? height : nil, alignment: .top)
            .clipped()
    }
}
