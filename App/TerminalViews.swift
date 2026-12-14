import AppKit
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

/// Terminals open in one place — a project's bottom panel, the Sandboxes page; the one shown, and opening, naming
/// and closing them. Their shells keep running while another terminal or page shows.
@MainActor
@Observable
final class TerminalList {
    private(set) var sessions: [TerminalSession] = []
    var shownID: TerminalSession.ID?
    /// Names the user gave, which win over what the shell calls itself.
    private var names: [TerminalSession.ID: String] = [:]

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
        names[session.id] = nil
        let index = sessions.firstIndex { $0.id == session.id }
        sessions.removeAll { $0.id == session.id }
        if shownID == session.id, let index {
            shownID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
        }
    }

    func closeAll() {
        for session in sessions { close(session) }
    }

    /// The name the user gave, else the kind of shell it is — what the shell calls itself (user@host:folder) is
    /// in its row's tooltip.
    func title(of session: TerminalSession) -> String {
        names[session.id] ?? session.name
    }

    func rename(_ session: TerminalSession, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        names[session.id] = trimmed.isEmpty ? nil : trimmed
    }
}

/// A kind of terminal to open: a shell on the project's host, another shell on this Mac…
struct TerminalProfile: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let launch: ProcessLaunch
}

/// The terminal panel's controls, as VS Code has them: the shown terminal's name when it is the only one, a shell
/// that ended started again, a new terminal (+, its arrow choosing the shell), ending the shown one.
struct TerminalControls: View {
    let list: TerminalList
    /// What a new terminal can be; the first is what + opens. None: no +.
    let profiles: [TerminalProfile]

    var body: some View {
        HStack(spacing: 12) {
            if list.sessions.count == 1, let session = list.shown {
                Label { Text(verbatim: list.title(of: session)).lineLimit(1) } icon: { TerminalStateIcon(session: session) }
                    .font(.caption)
                    .padding(.leading, 6)
            }
            Spacer(minLength: 8)
            if let session = list.shown, !session.isRunning {
                Button { session.restart() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Start the shell again")
                    .accessibilityLabel("Start the shell again")
            }
            if let first = profiles.first {
                Menu {
                    ForEach(profiles) { profile in
                        Button { open(profile) } label: { Label(profile.title, systemImage: profile.symbol) }
                    }
                } label: {
                    Image(systemName: "plus")
                } primaryAction: {
                    open(first)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("New Terminal (\(first.title)); the arrow chooses another shell")
                .accessibilityLabel("New Terminal")
            }
            if let session = list.shown {
                Button { list.close(session) } label: { Image(systemName: "trash") }
                    .help("Kill the terminal")
                    .accessibilityLabel("Kill the terminal")
            }
        }
        .buttonStyle(.borderless)
    }

    private func open(_ profile: TerminalProfile) {
        list.open(name: profile.title, launch: profile.launch)
    }
}

/// The shown terminal, and beside it on the right the list of terminals once there are two: each with its state
/// and name, chosen with a click, renamed, started again or killed from its menu.
struct TerminalArea: View {
    let list: TerminalList
    @AppStorage("TerminalListWidth") private var listWidth = 200.0
    @State private var renaming: TerminalSession?
    @State private var newName = ""

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if let session = list.shown {
                    TerminalPane(session: session)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if list.sessions.count > 1 {
                Rectangle().fill(StudioColor.hairline).frame(width: 1)
                    .overlay {
                        // A wider grip to drag than the line itself.
                        Color.clear.frame(width: 8).contentShape(Rectangle())
                            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                            .gesture(DragGesture().onChanged { value in
                                listWidth = min(420, max(140, listWidth - value.translation.width))
                            })
                    }
                sessionList
                    .frame(width: listWidth)
            }
        }
        .alert("Rename Terminal", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let renaming { list.rename(renaming, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var sessionList: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(list.sessions) { session in
                    TerminalRow(session: session, title: list.title(of: session), isShown: list.shown?.id == session.id) {
                        list.shownID = session.id
                    } kill: {
                        list.close(session)
                    }
                    .contextMenu {
                        Button("Rename…") {
                            newName = list.title(of: session)
                            renaming = session
                        }
                        if !session.isRunning {
                            Button("Start Again") { session.restart() }
                        }
                        Divider()
                        Button("Kill Terminal", role: .destructive) { list.close(session) }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.automatic)
    }
}

private struct TerminalRow: View {
    let session: TerminalSession
    let title: String
    let isShown: Bool
    let show: () -> Void
    let kill: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            TerminalStateIcon(session: session)
            Text(verbatim: title)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if hovering {
                Button(action: kill) { Image(systemName: "trash").font(.caption) }
                    .buttonStyle(.borderless)
                    .help("Kill the terminal")
                    .accessibilityLabel("Kill the terminal")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(isShown ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .leading) {
            if isShown { Rectangle().fill(StudioColor.accent).frame(width: 2) }
        }
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: show)
        .help(Text(verbatim: session.displayTitle))
    }
}

/// A terminal's state at a glance: a running shell, one that ended well, or one that failed.
struct TerminalStateIcon: View {
    let session: TerminalSession

    var body: some View {
        switch session.state {
        case .running:
            Image(systemName: "apple.terminal").foregroundStyle(.secondary)
        case .ended(let status) where status == 0 || status == nil:
            Image(systemName: "checkmark").foregroundStyle(StudioColor.success)
        case .ended:
            Image(systemName: "xmark").foregroundStyle(StudioColor.failure)
        }
    }
}

/// The shown terminal's screen. The session keeps its view, so this only puts it in place and gives it the keyboard.
struct TerminalPane: NSViewRepresentable {
    let session: TerminalSession
    // Read so that a change in Settings reaches the shown terminal (updateNSView gives it the font).
    @AppStorage(TerminalSettings.fontNameKey) private var fontName = ""
    @AppStorage(TerminalSettings.fontSizeKey) private var fontSize = 0.0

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
