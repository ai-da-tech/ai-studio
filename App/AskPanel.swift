import AgentKit
import AppKit
import StudioArt
import SwiftUI

/// The ⌃⌥Space panel: floats over every app and Space and takes typing without activating AI Studio,
/// so the app the user was in stays in front. It grows when the agent starts working.
@MainActor
final class AskPanelController {
    static let width: CGFloat = 680
    static let compactHeight: CGFloat = 104
    static let expandedHeight: CGFloat = 480

    let session = AgentSession()
    private var panel: NSPanel?

    func toggle() {
        if panel?.isVisible == true { close() } else { show() }
    }

    /// Opens the panel in the upper middle of `window`, or of the main screen when there is none.
    func show(over window: NSWindow? = nil) {
        let panel = panel ?? makePanel()
        self.panel = panel
        if let frame = window?.frame ?? NSScreen.main?.visibleFrame {
            let top = frame.maxY - frame.height * 0.3 + panel.frame.height
            panel.setFrame(NSRect(x: frame.midX - Self.width / 2, y: top - panel.frame.height, width: Self.width, height: panel.frame.height), display: true)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    /// Closing ends the conversation: a waiting approval is denied and the run stops.
    func close() {
        session.reset()
        panel?.orderOut(nil)
        setExpanded(false)
    }

    /// Grows or shrinks the panel downwards, keeping its top edge where the user put it.
    func setExpanded(_ expanded: Bool) {
        guard let panel else { return }
        let height = expanded ? Self.expandedHeight : Self.compactHeight
        guard panel.frame.height != height else { return }
        var frame = panel.frame
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        panel.setFrame(frame, display: true, animate: panel.isVisible)
    }

    private func makePanel() -> NSPanel {
        let panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.compactHeight),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.onCancel = { [weak self] in self?.close() }
        let hosting = NSHostingView(rootView: AskView(
            session: session,
            close: { [weak self] in self?.close() },
            expand: { [weak self] in self?.setExpanded($0) }
        ))
        // The panel's size is set here, never by the hosting view: letting it resize the window during layout crashes AppKit.
        hosting.sizingOptions = []
        // AppKit's glass, not SwiftUI's: only it sees through a borderless window to what lies behind.
        let glass = NSGlassEffectView()
        glass.cornerRadius = 22
        glass.contentView = hosting
        panel.contentView = glass
        return panel
    }
}

/// A borderless panel can't become key on its own, and without that the text field gets no typing.
private final class KeyPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

private struct AskView: View {
    let session: AgentSession
    let close: () -> Void
    let expand: (Bool) -> Void
    @State private var question = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScanBar(isActive: session.isRunning)
            HStack(spacing: 14) {
                HaloMark(isThinking: session.isRunning && session.transcript.isThinking)
                    .frame(width: 30, height: 30)
                TextField("Ask \(session.agent.displayName)…", text: $question)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .disabled(session.isRunning)
                    .onSubmit {
                        session.ask(question)
                        question = ""
                    }
                AgentChip(agent: session.agent, model: ProviderSettings.model(for: ProviderSettings.provider))
            }
            .padding(.horizontal, 18)
            .frame(height: 70)
            if session.hasActivity {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            RunView(transcript: session.transcript)
                            if session.transcript.isRefused {
                                Text("The model declined to continue.")
                                    .foregroundStyle(StudioColor.waiting)
                            }
                            if let error = session.errorMessage {
                                Text(verbatim: error)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(StudioColor.failure)
                                    .textSelection(.enabled)
                            }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                    }
                    .onChange(of: session.transcript) { proxy.scrollTo("end", anchor: .bottom) }
                }
                if let approval = session.approval {
                    ApprovalBar(approval: approval, agent: session.agent) { session.resolve($0) }
                }
            }
            Spacer(minLength: 0)
            Divider()
            PanelFooter(stepCount: session.isRunning ? session.transcript.steps.count : nil, maxSteps: session.agent.maxSteps)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
        .onChange(of: session.hasActivity) { _, active in expand(active) }
        .onChange(of: session.isRunning) { _, running in if !running { focused = true } }
        .onExitCommand(perform: close)
    }
}

/// The agent asks to run a tool: what it wants to do, and the user's three answers.
private struct ApprovalBar: View {
    let approval: AgentSession.Approval
    let agent: AgentProfile
    let resolve: (AgentSession.Choice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .foregroundStyle(StudioColor.waiting)
                Text("Run \(Text(verbatim: approval.spec.name).foregroundStyle(StudioColor.identifier))?")
                    .font(.callout.weight(.semibold))
            }
            if !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button("Allow once") { resolve(.once) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                if !approval.spec.alwaysAsks {
                    Button("Allow for @\(agent.id)") { resolve(.forAgent) }
                }
                Spacer()
                Button("Deny", role: .cancel) { resolve(.deny) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(StudioColor.waiting.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.waiting.opacity(0.35)))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// The call's arguments as the user should see them: a command or path alone, otherwise the JSON.
    private var summary: String {
        let arguments = approval.call.arguments
        for key in ["command", "target", "path", "text"] {
            if let value = arguments[key]?.stringValue { return value }
        }
        if case .object(let fields) = arguments, fields.isEmpty { return "" }
        return String(decoding: arguments.json(), as: UTF8.self)
    }
}

/// Keys on the left; while the agent works, how far it has gone on the right.
private struct PanelFooter: View {
    let stepCount: Int?
    let maxSteps: Int

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                Keycap("↩")
                Text("Ask")
            }
            HStack(spacing: 5) {
                Keycap("esc")
                Text("Close")
            }
            Spacer()
            if let stepCount {
                Text("step \(stepCount) of \(maxSteps)")
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .frame(height: 34)
    }
}

/// A key as printed on the keyboard.
private struct Keycap: View {
    let key: String

    init(_ key: String) {
        self.key = key
    }

    var body: some View {
        Text(verbatim: key)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 16)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// A 2-point line across the top of the panel; while the agent works, the accent sweeps along it.
private struct ScanBar: View {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(StudioColor.track)
                if isActive {
                    if reduceMotion {
                        Rectangle().fill(StudioColor.accent)
                    } else {
                        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                            let phase = (context.date.timeIntervalSinceReferenceDate / 1.8).truncatingRemainder(dividingBy: 1)
                            let width = geometry.size.width * 0.4
                            LinearGradient(colors: [.clear, StudioColor.accent, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: width)
                                .offset(x: -width + phase * (geometry.size.width + width))
                        }
                    }
                }
            }
        }
        .frame(height: 2)
        .clipped()
        .opacity(isActive ? 1 : 0)
        .accessibilityHidden(true)
    }
}

/// Who answers: the agent's handle and, once one is chosen, its model.
private struct AgentChip: View {
    let agent: AgentProfile
    let model: String

    var body: some View {
        Text(verbatim: model.isEmpty ? "@\(agent.id)" : "@\(agent.id) · \(model)")
            .font(.caption.weight(.medium))
            .foregroundStyle(StudioColor.identifier)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.6), in: Capsule())
    }
}
