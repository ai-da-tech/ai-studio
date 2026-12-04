import AppKit
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

/// Terminals open in one place — a project's bottom panel, the Sandboxes page — as tabs; the one shown, and opening
/// and closing them. Their shells keep running while another tab or page shows.
@MainActor
@Observable
final class TerminalList {
    private(set) var sessions: [TerminalSession] = []
    var shownID: TerminalSession.ID?

    var shown: TerminalSession? {
        sessions.first { $0.id == shownID } ?? sessions.last
    }

    @discardableResult
    func open(name: String, launch: ProcessLaunch) -> TerminalSession {
        let session = TerminalSession(name: name, launch: launch)
        sessions.append(session)
        shownID = session.id
        return session
    }

    func close(_ session: TerminalSession) {
        session.close()
        sessions.removeAll { $0.id == session.id }
        if shownID == session.id { shownID = sessions.last?.id }
    }
}

/// A strip of terminal tabs: each with its shell's state and title, a close button, and what to do with the shown one.
struct TerminalTabStrip<Trailing: View>: View {
    let list: TerminalList
    /// Opens another shell, where there is one to open.
    var newShell: (() -> Void)?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(list.sessions) { tab($0) }
                    if let newShell {
                        Button(action: newShell) { Image(systemName: "plus") }
                            .help("New Terminal")
                            .accessibilityLabel("New Terminal")
                            .padding(.horizontal, 10)
                    }
                }
            }
            .scrollIndicators(.never)
            Spacer(minLength: 8)
            if let session = list.shown, !session.isRunning {
                Button { session.restart() } label: { Label("Start Again", systemImage: "arrow.clockwise") }
                    .help("Start the shell again")
                    .padding(.trailing, 10)
            }
            trailing()
        }
        .buttonStyle(.borderless)
    }

    private func tab(_ session: TerminalSession) -> some View {
        let shown = list.shown?.id == session.id
        return HStack(spacing: 6) {
            Image(systemName: "terminal")
                .font(.caption)
                .foregroundStyle(session.isRunning ? StudioColor.success : Color.secondary)
            Text(verbatim: session.displayTitle)
                .font(.caption)
                .lineLimit(1)
                .frame(maxWidth: 180)
            Button { list.close(session) } label: {
                Image(systemName: "xmark").font(.caption2)
            }
            .buttonStyle(.borderless)
            .help(session.isRunning ? "End the shell and close" : "Close")
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(shown ? AnyShapeStyle(.quaternary.opacity(0.5)) : AnyShapeStyle(.clear))
        .overlay(alignment: .bottom) {
            if shown { Rectangle().fill(StudioColor.accent).frame(height: 2) }
        }
        .contentShape(Rectangle())
        .onTapGesture { list.shownID = session.id }
        .help(Text(verbatim: session.name))
    }
}

/// The shown terminal's screen. The session keeps its view, so this only puts it in place and gives it the keyboard.
struct TerminalPane: NSViewRepresentable {
    let session: TerminalSession

    func makeNSView(context: Context) -> Container {
        let container = Container()
        container.session = session
        place(in: container)
        return container
    }

    func updateNSView(_ container: Container, context: Context) {
        container.session = session
        if container.subviews.first !== session.view { place(in: container) }
        session.use(container.effectiveAppearance)
    }

    /// Holds the shown terminal, and gives it its colours when the appearance changes.
    final class Container: NSView {
        var session: TerminalSession?

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            session?.use(effectiveAppearance)
        }
    }

    private func place(in container: Container) {
        container.subviews.forEach { $0.removeFromSuperview() }
        let view = session.view
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        session.use(container.effectiveAppearance)
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
    }
}
