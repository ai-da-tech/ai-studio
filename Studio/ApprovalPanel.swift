import AppKit
import SwiftUI

/// An agent's question, answered in a small window that floats over whatever is open: a click on its notification
/// shows it here rather than turning the main window to the task — which moved the screen an agent was looking at
/// (the user, 2026-12-16: @architect's app_ui then read another project's page). Open Task goes to the task.
@MainActor
enum ApprovalPanel {
    private static var panel: NSPanel?

    static func show(_ session: AgentSession, task: UUID, title: String) {
        let view = ApprovalPanelView(session: session, title: title,
                                     openTask: {
                                         close()
                                         SidebarItem.openTask(task)
                                     },
                                     close: close)
        let host = NSHostingController(rootView: view.glassWindow())
        host.sizingOptions = [.preferredContentSize]
        let panel = panel ?? {
            let made = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 200),
                               styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                               backing: .buffered, defer: true)
            made.level = .floating
            made.hidesOnDeactivate = false
            made.isReleasedWhenClosed = false
            made.titlebarAppearsTransparent = true
            made.isMovableByWindowBackground = true
            made.makeGlass()
            // Only the close button, of macOS's usual size (a utility window's were smaller — the user, 2026-12-17):
            // a panel isn't minimised or zoomed, and their grey buttons did nothing.
            made.standardWindowButton(.miniaturizeButton)?.isHidden = true
            made.standardWindowButton(.zoomButton)?.isHidden = true
            made.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return made
        }()
        panel.title = String(localized: "An Agent Asks")
        panel.contentViewController = host
        if self.panel == nil, let screen = NSScreen.main {
            // Top right, where notifications come from.
            let frame = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - 540, y: frame.maxY - 20))
        }
        self.panel = panel
        panel.orderFrontRegardless()
    }

    static func close() {
        panel?.orderOut(nil)
        panel?.contentViewController = nil
    }
}

extension NSPanel {
    /// A floating panel of Liquid Glass (the user's request of 2026-12-17): the window clear, its view the glass.
    func makeGlass() {
        isOpaque = false
        backgroundColor = .clear
    }
}

extension View {
    /// The view of a panel made glass with `makeGlass()`: Liquid Glass with the window's corners.
    /// The glass is behind the view and under the title bar too, so a view reaching up there isn't cut off.
    func glassWindow() -> some View {
        background {
            Color.clear
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
                .ignoresSafeArea()
        }
    }
}

private struct ApprovalPanelView: View {
    let session: AgentSession
    let title: String
    let openTask: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                AgentAvatar(agentID: session.agent.id, size: 20)
                Text(verbatim: title)
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button("Open Task", action: openTask)
                    .controlSize(.small)
            }
            if let approval = session.approval {
                ApprovalCard(approval: approval, isTask: session.scope != .chats) { choice in
                    guard session.approval?.id == approval.id else { return }
                    session.resolve(choice)
                }
            } else {
                Text("Answered.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .padding(.top, -4)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        // The last question answered, the window goes; the next one of this agent shows in its place.
        .onChange(of: session.approval == nil) { _, answered in
            if answered { close() }
        }
    }
}
