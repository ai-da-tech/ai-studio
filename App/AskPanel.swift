import AgentKit
import AppKit
import NimbArt
import SwiftUI

/// The ⌃⌥Space panel: floats over every app and Space and takes typing without activating Nimb,
/// so the app the user was in stays in front.
@MainActor
final class AskPanelController {
    private var panel: NSPanel?

    func toggle() {
        if panel?.isVisible == true { close() } else { show() }
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - frame.height * 0.3))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 104),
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
        let hosting = NSHostingView(rootView: AskView { [weak self] in self?.close() })
        // A fixed panel: letting the hosting view resize the window during layout crashes AppKit.
        hosting.sizingOptions = []
        panel.contentView = hosting
        return panel
    }
}

/// A borderless panel can't become key on its own, and without that the text field gets no typing.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

private struct AskView: View {
    let close: () -> Void
    var agent = AgentProfile.general
    @State private var question = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                HaloMark().frame(width: 34, height: 34)
                TextField("Ask \(agent.displayName)…", text: $question)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit {
                        // Stage 1 (docs/ROADMAP.md) runs the agent here.
                    }
                AgentChip(agent: agent)
            }
            .padding(.horizontal, 18)
            .frame(maxHeight: .infinity)
            Divider()
            HStack {
                Text("↩ ask")
                Spacer()
                Text("esc close")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(height: 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onAppear { focused = true }
        .onExitCommand(perform: close)
    }
}

/// Who answers: the agent's handle and, once one is chosen, its model.
private struct AgentChip: View {
    let agent: AgentProfile

    var body: some View {
        Text(verbatim: agent.model.isEmpty ? "@\(agent.id)" : "@\(agent.id) · \(agent.model)")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
